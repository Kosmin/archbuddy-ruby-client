# frozen_string_literal: true

require "dry/cli"
require "fileutils"
require_relative "../collect"
require_relative "../collect/boundary_override"
require_relative "../collect/engine_preflight"
require_relative "../cache/checker"
require_relative "../cache/collect_manifest"

module Archbuddy
  module CLI
    # `archbuddy collect PATH --out-dir ./out [--entrypoints ...]`
    #
    # The SOLE producer of id-map.yml. Runs the language adapter (via the
    # Registry), anonymizes through the single trust boundary, and emits the
    # opaque graph.yml plus the secret id-map.yml.
    class Collect < Dry::CLI::Command
      desc "Statically capture a codebase into graph.yml + secret id-map.yml"

      argument :path, required: true, desc: "Path to the codebase (dir or .rb file)"

      # The shared `.archbuddy/` workspace convention (mirrored by the engine):
      # collect writes graph.yml + id-map.yml here so the flow needs no flags.
      option :out_dir, desc: "Output directory for graph.yml + id-map.yml (default: #{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/)"
      option :language, default: "ruby", desc: "Adapter language"
      option :entrypoints, default: "default",
                           desc: "Entrypoint strategy: default|controllers|all_public|none"
      option :entrypoint_pattern, type: :array, default: [],
                                  desc: "Additional entrypoint fq-symbol regex(es)"
      option :probes, default: "all",
                      desc: "Framework probe selection: all|none|comma,list (e.g. grape,sidekiq_dispatch)"
      option :root_types, default: "all",
                          desc: "Ingress root-seeder selection: all|none|comma,list (e.g. jobs). " \
                                "Unknown names select nothing (lenient)."
      option :changed, type: :boolean, default: false,
                       desc: "Incremental collect: reuse unchanged files' cached parse, re-parse only changed"
      option :base_ref, type: :string, default: nil,
                        desc: "Optional git base ref for the --changed fast-path pre-filter (e.g. origin/main)"
      option :check, type: :boolean, default: false,
                     desc: "CI staleness gate: regenerate the committed cache + assert it matches what is committed (git diff). Exit 1 on drift, 2 when there is no committed baseline."

      def call(path:, language:, entrypoints:, entrypoint_pattern:, probes: "all",
               root_types: "all", out_dir: nil, changed: false, base_ref: nil, check: false, **)
        # W1: `path` is the codebase to scan AND the TARGET repo root. The
        # committed cache (aggregate + detail tree) + the default `.archbuddy/`
        # workspace belong under the TARGET, not Dir.pwd — so `collect <target>`
        # from a different CWD writes into the target repo. Default to CWD when
        # the target IS the current directory (the existing behavior).
        Archbuddy::Collect::EnginePreflight.check!

        target_root = File.expand_path(path)

        # R3-1: `--check` is the CI staleness gate. It regenerates the committed
        # cache (a full re-collect) and asserts it matches what is committed via
        # `git diff`, exiting non-zero on drift and LOUD (exit 2) when there is no
        # committed baseline at all — never a vacuous pass. Delegated to
        # Cache::Checker (baseline + diff policy) with the regenerate step
        # injected, so this command owns only the wiring.
        if check
          exit run_check(target_root, path, language, entrypoints, entrypoint_pattern, probes, root_types)
        end
        # --out-dir is OPTIONAL: default to the TARGET's `.archbuddy/` workspace so
        # `archbuddy collect .` works with no flags. When we fall back to the
        # default AND the target is inside a git repo, auto-ensure `.archbuddy/` is
        # LOCALLY ignored (via .git/info/exclude — never the tracked .gitignore)
        # so the existing gitignore-before-secret guard in the Emitter passes
        # without the user thinking about it. For an EXPLICIT --out-dir we do NOT
        # touch any ignore file: the guard refuses if the path the USER chose is
        # not ignored (we never silently edit ignores for a user-chosen path).
        using_default_out_dir = out_dir.nil?
        out_dir ||= File.join(target_root, Archbuddy::Collect::DEFAULT_WORKSPACE_DIR)

        ensure_default_workspace_excluded!(target_root) if using_default_out_dir

        config = Archbuddy::Collect::Config.new(
          language:            language,
          entrypoint_strategy: entrypoints,
          entrypoint_patterns: entrypoint_pattern,
          probes:              probes,
          root_types:          root_types,
          # configurator W4 (C11): the ONE delegation. Discovery, validation,
          # merge and the FAILURE POLICY all belong to BoundaryOverride (which
          # mirrors EnginePreflight above: a malformed override fails the run
          # naming the offending key, and never degrades to "ignore the file
          # and carry on"). This command owns no part of that.
          boundary_override:   Archbuddy::Collect::BoundaryOverride.load!(target_root)
        )

        adapter        = Archbuddy::Collect::Registry.for(language).new(path, config)
        # C2: --changed selects the incremental collect (reuse unchanged files'
        # cached parse from the machine-local .archbuddy/.cache/, re-parse only
        # changed). Default :full parses everything (first run / reset).
        collect_mode   = changed ? :incremental : :full
        adapter_result =
          begin
            adapter.collect(mode: collect_mode, base_ref: base_ref)
          rescue Archbuddy::Collect::Adapters::Ruby::FileEnumerator::NoSourceError => e
            warn "error: #{e.message}"
            exit 1
          end

        anon = Archbuddy::Collect::Anonymizer.new(
          adapter_result,
          tool: "archbuddy #{Archbuddy::VERSION}",
          adapter: language
        ).call

        # graph 1.8: fuse the COMMITTED asserted-graph overlay, if the repo keeps
        # one. Applied AFTER anonymization and BEFORE emission so asserted nodes
        # are minted and id-mapped exactly like collected ones — real names reach
        # the secret id-map only, never graph.yml. A missing overlay returns the
        # result untouched, so repos without one pay nothing.
        overlay = Archbuddy::Collect::ManualOverlay.new(project_root: target_root)
        anon =
          begin
            overlay.apply(anon)
          rescue Archbuddy::Collect::ManualOverlay::Error => e
            warn "error: #{e.message}"
            exit 1
          end
        if overlay.exist?
          r = overlay.report
          warn "manual overlay: +#{r.edges_added} edges, +#{r.nodes_added} nodes" \
               "#{r.edges_redundant.positive? ? ", #{r.edges_redundant} already observed" : ''}"
        end

        # W1: the Emitter writes the COMMITTED cache under the TARGET repo root,
        # not Dir.pwd — so the detail tree + aggregate land in the target.
        # v0.10 W3 (Reconciliation 1): the collect-time diagnostics carrier rides
        # along so the committed aggregate's `egress` + `dynamic_dispatch` blocks
        # fold from the single producer→writer handshake (counts only — the
        # diagnostics hash NEVER reaches graph.yml).
        paths = Archbuddy::Collect::Emitter.new(out_dir: out_dir, project_root: target_root).emit(
          graph: anon.graph, id_map: anon.id_map, diagnostics: adapter_result.diagnostics
        )

        # v0.15 P2-T6 (P6 exactness): record the enumerated file set + content
        # hashes so head freshness is an exact, mtime-free check. Re-enumerate
        # with the SAME config the collect used (measured hash-pass cost
        # 0.045 s / 0.71 s at 192 / 5,017 files). Gitignored speed-cache path —
        # zero committed-diff impact.
        enumerated = Archbuddy::Collect::Adapters::Ruby::FileEnumerator
                     .new(path, config).files.map(&:last)
        Archbuddy::Cache::CollectManifest.write(project_root: target_root, files: enumerated)

        # Which unknown types stand in the way of unresolved calls, for an agent
        # (`archbuddy types questions`) or a test-run recorder to answer.
        questions = adapter_result.respond_to?(:type_questions) ? adapter_result.type_questions : nil
        Archbuddy::Collect::TypeRecords.write_questions(target_root, questions) if questions

        skipped = adapter_result.diagnostics[:meta_sites_skipped].to_i
        if skipped.positive?
          warn "note: #{skipped} metaprogramming call site#{'s' if skipped != 1} skipped (no edges)"
        end

        # v0.12 CL-C (A9): the two arity/escape counters — same channel and
        # print discipline as the meta-sites note (diagnostics only, never
        # graph content; per-reason breakdown deferred to v0.13).
        unresolved = adapter_result.diagnostics[:arity_unresolved].to_i
        if unresolved.positive?
          warn "note: #{unresolved} method#{'s' if unresolved != 1} with unresolved outcome arity (field omitted)"
        end

        escaping = adapter_result.diagnostics[:escaping_defs].to_i
        if escaping.positive?
          warn "note: #{escaping} escaping def#{'s' if escaping != 1} (block/yield/callable boundary crossing)"
        end

        # Framework-probe provenance (W3 / L5 / P4). The per-probe-name tally
        # rides the diagnostics channel ONLY (never graph.yml). Mirror the
        # meta-sites note: print only when at least one probe resolved an edge.
        probe_edges = adapter_result.diagnostics[:probe_edges] || {}
        probe_total = probe_edges.values.sum
        if probe_total.positive?
          breakdown = probe_edges.map { |probe, count| "#{probe}=#{count}" }.join(" ")
          warn "note: #{probe_total} edge#{'s' if probe_total != 1} recovered by framework probes (#{breakdown})"
        end

        # configurator W4 (C13): WHY the unresolved call sites are unresolved,
        # split by receiver shape. Same channel and print discipline as the
        # notes above (diagnostics only, never graph content); printed only when
        # at least one call site went unresolved, so a fully-resolved run stays
        # silent rather than emitting a row of zeros.
        shape_counts = adapter_result.diagnostics[:receiver_shape_counts] || {}
        if shape_counts.values.sum.positive?
          breakdown = shape_counts.sort_by { |shape, _| shape.to_s }.map { |s, c| "#{s}=#{c}" }.join(" ")
          warn "note: #{shape_counts.values.sum} unresolved call site" \
               "#{'s' if shape_counts.values.sum != 1} by receiver shape (#{breakdown})"
        end

        # ...and immediately, how much of that could have mattered. The count
        # above on its own reads as a two-thirds failure and is not one: an
        # unresolved call already costs 1, so wherever the real target is a leaf
        # the score is ALREADY what perfect resolution would produce. Printing
        # the raw number alone overstates the blind spot by an order of
        # magnitude — measured, 65.9% of it is provably cost-1.
        print_unresolved_census(adapter_result.diagnostics[:unresolved_census])

        # M3: a run that finds NO entrypoints leaves the engine unable to
        # compute reachability (dead, path_length). Surface that as a clear
        # stderr WARNING — a diagnostic, never graph content — instead of
        # silently emitting `entrypoints: []`. We do NOT auto-switch the
        # strategy; we just tell the user how to get a useful surface.
        if adapter_result.entrypoints.empty?
          warn "warning: no entrypoints detected with strategy '#{entrypoints}'. " \
               "Reachability metrics (dead, path_length) will be unavailable. " \
               "For a non-Rails library, re-run with --entrypoints all_public."
        end

        warn "wrote #{paths[:graph]}"
        warn "wrote #{paths[:id_map]} (SECRET — gitignored, never share)"
      end

      private

      # R3-1: regenerate the committed cache in place (a full re-collect +
      # de-anon-at-write), then let Cache::Checker apply the baseline + git-diff
      # policy and return the process exit code (0 clean / 1 drift / 2 no
      # baseline). NEVER reads the SECRET id-map — the committed cache is
      # real-name and the check only touches source + committed cache + git.
      def run_check(target_root, path, language, entrypoints, entrypoint_pattern, probes, root_types = "all")
        # W1: the staleness gate baselines + diffs the committed cache in the
        # TARGET repo (the codebase being scanned), not Dir.pwd.
        checker = Archbuddy::Cache::Checker.new(project_root: target_root)
        checker.check do
          # Full re-collect (NOT --changed): re-hash + re-parse every file so a
          # stale committed fragment can't survive behind a matching speed-cache
          # blob. This rewrites the committed aggregate + detail tree; a
          # collect-only regenerate preserves the committed scores block.
          call(
            path: path, language: language, entrypoints: entrypoints,
            entrypoint_pattern: entrypoint_pattern, probes: probes,
            root_types: root_types, out_dir: nil, changed: false, base_ref: nil,
            check: false
          )
        end
      end

      # v0.8 (C1-3): the SECRET sub-paths that must NEVER be committed in an
      # AUDITED repo. The committed layout (archbuddy-findings.json + the
      # `.archbuddy/<mirrored-source>` detail tree) is intentionally LEFT
      # STAGEABLE so a PR shows its score-delta (L1/L5). We therefore narrow the
      # local exclude from the whole `.archbuddy/` dir to ONLY:
      #   - `.archbuddy/id-map.yml`  — the SECRET real↔opaque map
      #   - `.archbuddy/.cache/`     — the machine-local speed cache (re-derivable)
      #   - the opaque interchange graph.yml/findings.yml (never committed)
      #   - de-anonymized report.* exports (real symbols — secret/local-only)
      SECRET_EXCLUDE_PATHS = [
        "#{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/id-map.yml",
        "#{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/.cache/",
        "#{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/graph.yml",
        "#{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/findings.yml",
        "#{Archbuddy::Collect::DEFAULT_WORKSPACE_DIR}/report.*"
      ].freeze

      # When the DEFAULT `.archbuddy/` workspace is used inside a git repo, ensure
      # the SECRET sub-paths are locally ignored so the id-map can be written
      # safely — WITHOUT ignoring the committable real-name cache. We append the
      # narrow SECRET paths to `.git/info/exclude` (a LOCAL ignore that does NOT
      # modify the user's tracked `.gitignore`). Idempotent per line, and each
      # line is skipped if already ignored by any means (e.g. the user's own
      # `.gitignore` already ignores the whole dir — a dogfood repo). Outside a
      # git repo we do nothing (no commit risk; the Emitter's filename fallback
      # still covers the secret).
      def ensure_default_workspace_excluded!(target_root)
        return unless git_repo?(target_root)

        exclude_file = File.join(git_dir(target_root), "info", "exclude")
        FileUtils.mkdir_p(File.dirname(exclude_file))

        SECRET_EXCLUDE_PATHS.each do |line|
          append_exclude_line(target_root, exclude_file, line)
        end
      end

      # Append one exclude line idempotently; skip if the target is already
      # ignored (by the tracked .gitignore, a prior run, etc.).
      def append_exclude_line(target_root, exclude_file, line)
        return if path_ignored?(target_root, line.chomp("/").chomp("*").chomp("."))

        existing = File.exist?(exclude_file) ? File.read(exclude_file) : ""
        return if existing.split("\n").map(&:strip).include?(line) # idempotent

        File.open(exclude_file, "a") do |f|
          f.print("\n") unless existing.empty? || existing.end_with?("\n")
          f.puts(line)
        end
        warn "note: added '#{line}' to .git/info/exclude (local-only) so the SECRET stays uncommitted"
      end

      def git_repo?(target_root)
        !git_dir(target_root).nil?
      end

      # Absolute path to the TARGET repo's .git directory (handles
      # worktrees/submodules where `git rev-parse --git-dir` may return a
      # non-default location). nil when the target is not inside a git repo.
      # Memoized per target_root so repeated calls in one command are cheap.
      def git_dir(target_root)
        @git_dir ||= {}
        return @git_dir[target_root] if @git_dir.key?(target_root)

        out = `git -C #{shell_escape(target_root)} rev-parse --absolute-git-dir 2>/dev/null`
        @git_dir[target_root] = ($?.success? && !out.strip.empty?) ? out.strip : nil
      rescue StandardError
        (@git_dir ||= {})[target_root] = nil
      end

      def path_ignored?(target_root, path)
        out = `git -C #{shell_escape(target_root)} check-ignore #{shell_escape(path)} 2>/dev/null`
        $?.success? && !out.strip.empty?
      rescue StandardError
        false
      end

      def shell_escape(str)
        "'#{str.gsub("'", "'\\\\''")}'"
      end

      # The unresolved population, split by whether resolving it could have
      # changed anything.
      #
      # Reported as a RANGE, not a number, and that is the honest shape of the
      # answer: the loose bound counts a site whenever ANY application method of
      # that name has a subtree, which for `id` or `call` is mostly coincidence;
      # the tight bound keeps only names with no definition outside the
      # application, where the match is unlikely to be accidental. The truth sits
      # between and nearer the tight end. Collapsing that to one figure would
      # trade a stated uncertainty for a false precision.
      def print_unresolved_census(census)
        return if census.nil? || census.total.zero?

        warn format("note:   ...of those, %d (%.1f%%) are provably cost-1 however they resolve " \
                    "(no in-app definition of the name, or every one is a leaf)",
                    census.cost_1, census.cost_1_share * 100)
        return if census.complex.zero?

        hot = census.top_names.map { |n, c| "#{n}=#{c}" }.join(" ")
        warn format("note:   ...%d could hide real complexity (%d with no gem-side namesake%s)",
                    census.complex, census.complex_exclusive, hot.empty? ? "" : ": #{hot}")
      end
    end
  end
end
