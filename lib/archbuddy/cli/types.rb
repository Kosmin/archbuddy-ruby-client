# frozen_string_literal: true

require "dry/cli"
require "prism"
require_relative "../collect/type_records"

module Archbuddy
  module CLI
    # `archbuddy types ...` — the types archbuddy cannot prove from source, and
    # the records an agent or a person adds for them (Collect::TypeRecords).
    #
    #   questions  which unknown types block the most unresolved calls
    #              (written by the last `archbuddy collect`)
    #   set        record a type for a parameter, a return value or an
    #              instance variable, stamped with the current source digest
    #   list       every record, and whether it is in use or stale
    module Types
      # Finds a method's `def ... end` the way the collector names it, so a
      # record is stamped with the digest the collector will compare.
      class Locator < Prism::Visitor
        def self.method_digest(root, rel_file, fq)
          abs = File.join(root, rel_file)
          return nil unless File.file?(abs)

          finder = new(fq)
          Prism.parse(File.read(abs)).value.accept(finder)
          finder.found && Archbuddy::Collect::TypeRecords.digest(finder.found.slice)
        end

        def self.file_digest(root, rel_file)
          abs = File.join(root, rel_file)
          File.file?(abs) ? Archbuddy::Collect::TypeRecords.digest(File.read(abs)) : nil
        end

        attr_reader :found

        def initialize(fq)
          @fq = fq
          @namespace = []
          super()
        end

        def visit_module_node(node) = within(node) { super }
        def visit_class_node(node) = within(node) { super }

        def visit_def_node(node)
          owner = @namespace.join("::")
          sep = node.receiver.nil? ? "#" : "."
          fq = owner.empty? ? node.name.to_s : "#{owner}#{sep}#{node.name}"
          @found ||= node if fq == @fq
          super
        end

        private

        def within(node)
          @namespace.push(node.constant_path.slice)
          yield
        ensure
          @namespace.pop
        end
      end

      class Questions < Dry::CLI::Command
        desc "List the unknown types that block the most unresolved calls (from the last collect)"
        argument :path, default: ".", desc: "Project root"
        option :limit, default: "20", desc: "How many to show"
        option :json, type: :boolean, default: false, desc: "Print the raw list as JSON"

        def call(path: ".", limit: "20", json: false, **)
          root = File.expand_path(path)
          questions = Archbuddy::Collect::TypeRecords.read_questions(root).first(limit.to_i)
          return puts(JSON.pretty_generate(questions)) if json
          return warn("archbuddy types: no questions — run `archbuddy collect #{path}` first") if questions.empty?

          questions.each_with_index { |q, i| puts line(i + 1, q) }
          puts
          puts "Record an answer with, for example:"
          puts "  archbuddy types set #{path} #{set_flags(questions.first)} --type ClassName --note \"why\""
        end

        private

        def line(rank, q)
          what = case q["kind"]
                 when "param" then "parameter `#{q['name']}` of #{q['method']}"
                 when "returns" then "what #{q['method']} returns"
                 when "ivar" then "#{q['name']} in #{q['class']}"
                 end
          "#{rank.to_s.rjust(3)}. #{what}  (#{q['file']}:#{q['line']})  " \
            "#{q['sites']} call(s): #{q['calls'].join(', ')}"
        end

        def set_flags(q)
          case q["kind"]
          when "param" then "--method '#{q['method']}' --param #{q['name']}"
          when "returns" then "--method '#{q['method']}' --returns"
          when "ivar" then "--class '#{q['class']}' --ivar #{q['name']}"
          end
        end
      end

      class Set < Dry::CLI::Command
        desc "Record the type of a parameter, a return value or an instance variable"
        argument :path, default: ".", desc: "Project root"
        option :type, required: true, desc: "Class name (a relation: Model::ActiveRecord_Relation)"
        option :method, desc: "Method, as the collector names it (Billing::Invoice#notify, Report.build)"
        option :param, desc: "Parameter name (with --method)"
        option :returns, type: :boolean, default: false, desc: "The method's return value (with --method)"
        option :class, desc: "Class whose instance variable this is (with --ivar)"
        option :ivar, desc: "Instance variable, with its @ (with --class)"
        option :file, desc: "Source file, relative to PATH (default: from the questions list)"
        option :note, desc: "Why this is the type — kept with the record"

        def call(path: ".", **opts)
          root = File.expand_path(path)
          row = slot(opts) or abort usage
          row["type"] = opts[:type]
          row["file"] = opts[:file] || question_file(root, row) or
            abort "archbuddy types set: --file is needed (the slot is not in the questions list)"
          row["digest"] = digest(root, row) or
            abort "archbuddy types set: could not find #{row['method'] || row['class']} in #{row['file']}"
          row["note"] = opts[:note] if opts[:note]
          Archbuddy::Collect::TypeRecords.record!(root, row)
          puts "recorded #{describe(row)} = #{row['type']} in #{Archbuddy::Collect::TypeRecords.path(root)}"
        end

        private

        def slot(opts)
          if opts[:method] && opts[:param] then { "method" => opts[:method], "param" => opts[:param] }
          elsif opts[:method] && opts[:returns] then { "method" => opts[:method], "returns" => true }
          elsif opts[:class] && opts[:ivar] then { "class" => opts[:class], "ivar" => opts[:ivar] }
          end
        end

        def usage
          "archbuddy types set: give --method with --param or --returns, or --class with --ivar"
        end

        def question_file(root, row)
          Archbuddy::Collect::TypeRecords.read_questions(root).find do |q|
            q["kind"] == kind(row) && (q["method"] || q["class"]) == (row["method"] || row["class"]) &&
              (q["name"] == (row["param"] || row["ivar"]))
          end&.fetch("file")
        end

        def kind(row)
          if row["ivar"] then "ivar"
          elsif row["param"] then "param"
          else "returns"
          end
        end

        def digest(root, row)
          if row["ivar"]
            Locator.file_digest(root, row["file"])
          else
            Locator.method_digest(root, row["file"], row["method"])
          end
        end

        def describe(row)
          case kind(row)
          when "param" then "parameter `#{row['param']}` of #{row['method']}"
          when "returns" then "what #{row['method']} returns"
          else "#{row['ivar']} in #{row['class']}"
          end
        end
      end

      class List < Dry::CLI::Command
        desc "List recorded types and whether each is in use or stale"
        argument :path, default: ".", desc: "Project root"

        def call(path: ".", **)
          root = File.expand_path(path)
          records = Archbuddy::Collect::TypeRecords.load(root)
          return puts("no recorded types (#{Archbuddy::Collect::TypeRecords.path(root)})") if records.empty?

          records.entries.group_by(&:key).each do |(kind, owner, name), entries|
            types = entries.map(&:type).uniq
            fresh = entries.select { |e| fresh?(root, e) }
            status = if fresh.empty? then "stale — the code changed; confirm with `types set`"
                     elsif fresh.map(&:type).uniq.size > 1 then "conflict — #{fresh.map(&:type).uniq.join(' vs ')}"
                     else "in use (#{fresh.map(&:source).uniq.join(', ')})"
                     end
            slot = kind == :returns ? "#{owner} returns" : "#{owner} #{name}"
            puts "#{slot} = #{types.join(' | ')}  [#{status}]"
          end
        end

        private

        def fresh?(root, entry)
          return false unless entry.file

          current = entry.kind == :ivar ? Locator.file_digest(root, entry.file) : Locator.method_digest(root, entry.file, entry.owner)
          current == entry.digest
        end
      end
    end
  end
end
