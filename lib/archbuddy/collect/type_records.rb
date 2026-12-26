# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "yaml"

module Archbuddy
  module Collect
    # Types the collector cannot prove from source, recorded instead: the type
    # of a method parameter, of what a method returns, or of an instance
    # variable.
    #
    # TWO SOURCES, ONE SHAPE.
    #   .archbuddy/types.yml           written by an agent or a person
    #                                  (`archbuddy types set`). Meant to be
    #                                  committed and reviewed like source.
    #   .archbuddy/.cache/observed/    written by a test-run recorder, one JSON
    #                                  file per process. Machine-local.
    # A hand-written record is `asserted`; a recorded observation `observed`.
    # Every edge that rests on one is labelled with that provenance.
    #
    # NOTHING IS DELETED, BUT A RECORD GOES QUIET WHEN ITS CODE CHANGES. Each
    # record carries the digest of the source it was made against: the method's
    # own `def ... end` for a parameter or return, the defining file for an
    # instance variable. While the digest matches, the record is used; once
    # the code moves on it is ignored (and listed as stale) until someone
    # confirms it again. An old claim never silently types new code.
    #
    # ONE TYPE OR NONE. When the fresh records for one slot name more than one
    # class, that is a real choice, not a vote: the slot stays unknown. A
    # `nil` value is not a type and is never recorded as one.
    class TypeRecords
      FILENAME     = "types.yml"
      OBSERVED_DIR = File.join(".cache", "observed")

      # A relation's runtime class names its model (`Order::ActiveRecord_Relation`).
      RELATION = /\A(.+)::ActiveRecord_(?:Relation|AssociationRelation|Associations_CollectionProxy)\z/

      Record = Struct.new(:fq, :relation, :evidence, keyword_init: true)

      Entry = Struct.new(:kind, :owner, :name, :type, :digest, :file, :source, :note, keyword_init: true) do
        def key = [kind, owner, name]
      end

      def self.digest(text)
        Digest::SHA256.hexdigest(text)
      end

      def self.path(root)
        File.join(root, ".archbuddy", FILENAME)
      end

      def self.observed_paths(root)
        Dir.glob(File.join(root, ".archbuddy", OBSERVED_DIR, "*.json")).sort
      end

      def self.load(root)
        new(read_asserted(path(root)) + observed_paths(root).flat_map { |p| read_observed(p) }, root: root)
      end

      def self.empty
        new([], root: nil)
      end

      QUESTIONS = File.join(".cache", "type_questions.json")

      def self.questions_path(root)
        File.join(root, ".archbuddy", QUESTIONS)
      end

      # The latest collect's ranked unknowns (see TypeQuestions).
      def self.write_questions(root, questions)
        path = questions_path(root)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.pretty_generate("questions" => questions))
      end

      def self.read_questions(root)
        path = questions_path(root)
        File.file?(path) ? Array(JSON.parse(File.read(path))["questions"]) : []
      rescue JSON::ParserError
        []
      end

      # Adds or replaces the hand-written record for one slot, keeping the
      # rest of the file as it was.
      # @param row [Hash] "method"+"param" | "method"+"returns" | "class"+"ivar",
      #   plus "type", "file", "digest" and an optional "note"
      def self.record!(root, row)
        path = path(root)
        doc = File.file?(path) ? (YAML.safe_load(File.read(path)) || {}) : {}
        rows = Array(doc["types"])
        entry = entry_from(row, :asserted) or raise ArgumentError, "incomplete type record: #{row.inspect}"
        rows.reject! { |r| (e = entry_from(r, :asserted)) && e.key == entry.key }
        rows << row
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, HEADER + YAML.dump("types" => rows).delete_prefix("---\n"))
      end

      HEADER = <<~TEXT
        # Types archbuddy cannot prove from source, recorded by agents or people
        # (`archbuddy types set`). Each record holds while the code it was made
        # against is unchanged (`digest`); after that it is ignored until
        # confirmed again. Edges that rest on one are labelled `asserted_type`.
      TEXT

      # @return [Array<Entry>] the hand-written records, in file order
      def self.read_asserted(path)
        return [] unless File.file?(path)

        doc = YAML.safe_load(File.read(path)) || {}
        Array(doc["types"]).filter_map { |row| entry_from(row, :asserted) }
      rescue Psych::Exception
        warn "archbuddy: #{path} is not valid YAML; recorded types ignored"
        []
      end

      # One observation file: rows like the YAML ones, with `types` a
      # { class name => times seen } map instead of one `type`.
      def self.read_observed(path)
        Array(JSON.parse(File.read(path))["types"]).flat_map do |row|
          (row["types"] || {}).keys.reject { |t| t == "NilClass" }.filter_map do |type|
            entry_from(row.merge("type" => type), :observed)
          end
        end
      rescue JSON::ParserError, SystemCallError
        []
      end

      def self.entry_from(row, source)
        return nil unless row.is_a?(Hash) && row["type"].is_a?(String) && row["digest"].is_a?(String)

        kind, owner, name =
          if row["ivar"] then [:ivar, row["class"], row["ivar"]]
          elsif row["param"] then [:param, row["method"], row["param"].to_s]
          elsif row["returns"] then [:returns, row["method"], nil]
          end
        return nil unless kind && owner

        Entry.new(kind: kind, owner: owner, name: name, type: row["type"], digest: row["digest"],
                  file: row["file"], source: source, note: row["note"])
      end

      attr_reader :entries

      def initialize(entries, root:)
        @entries = entries
        @by_key = entries.group_by(&:key)
        @root = root
        @file_digests = {}
      end

      def empty? = @entries.empty?

      # @param digest [String] the method's current source digest
      # @return [Record, nil]
      def param(method_fq, name, digest:)
        pick([:param, method_fq, name]) { |e| e.digest == digest }
      end

      def returns(method_fq, digest:)
        pick([:returns, method_fq, nil]) { |e| e.digest == digest }
      end

      def ivar(class_fq, name)
        pick([:ivar, class_fq, name]) { |e| e.file && e.digest == file_digest(e.file) }
      end

      def ivar_names(class_fq)
        @ivar_names ||= @entries.select { |e| e.kind == :ivar }.group_by(&:owner)
                                .transform_values { |es| es.map(&:name).uniq }
        @ivar_names.fetch(class_fq, [])
      end

      private

      def pick(key, &fresh)
        current = (@by_key[key] || []).select(&fresh)
        types = current.map(&:type).uniq
        return nil unless types.size == 1

        evidence = current.any? { |e| e.source == :observed } ? :observed : :asserted
        model = RELATION.match(types.first)
        Record.new(fq: model ? model[1] : types.first, relation: !model.nil?, evidence: evidence)
      end

      def file_digest(rel)
        return nil unless @root

        @file_digests.fetch(rel) do
          abs = File.join(@root, rel)
          @file_digests[rel] = File.file?(abs) ? self.class.digest(File.read(abs)) : nil
        end
      end
    end
  end
end
