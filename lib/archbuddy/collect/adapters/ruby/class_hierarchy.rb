# frozen_string_literal: true

require "set"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # Which classes inherit from which — read DOWNWARD, from a class to
        # its subclasses, so a call on a class can find the overrides that
        # may run instead.
        #
        # The symbol table already walks UP (ancestor_method_fq) for the
        # method a class inherits. This is the other direction, and it needs
        # full names: source records a superclass as written (`< Plan` inside
        # `module Billing`), so a written name is resolved the way Ruby looks
        # up a nested constant — innermost enclosing namespace first — and
        # only to a class that is known. When source records none (a reopened
        # class, or an override of a class defined in a gem or engine), the
        # boot-reflection ancestry supplies the full name. PARSED WINS, as in
        # the symbol table: reflection only fills a link source did not have.
        class ClassHierarchy
          def initialize(table)
            @table = table
          end

          # Every class that inherits from `fq`, at any depth, nearest first.
          # @return [Array<String>]
          def descendants(fq)
            (@descendants ||= {})[fq] ||= begin
              out = []
              queue = children[fq].dup
              until queue.empty?
                c = queue.shift
                next if out.include?(c) || c == fq

                out << c
                queue.concat(children[c])
              end
              out.freeze
            end
          end

          # The class `fq` inherits from, as a full name, or nil when unknown.
          # The step UP that matches `descendants`' step down.
          def parent(fq)
            (@parents ||= {}).fetch(fq) { @parents[fq] = superclass_fq(fq) }
          end

          private

          def children
            @children ||= begin
              map = Hash.new { |h, k| h[k] = [] }
              known_classes.each do |cls|
                up = parent(cls)
                map[up] << cls if up && up != cls
              end
              map.each_value(&:sort!)
              map
            end
          end

          def superclass_fq(cls)
            written = @table.classes[cls]&.superclass
            (written && resolve_written(written, cls)) || @table.ancestry[cls]
          end

          # `< Plan` written inside `Billing::Plan::Annual` names the
          # first of Billing::Plan::Plan, Billing::Plan, Plan that is a known
          # class. A leading `::` starts at the top level.
          def resolve_written(written, cls)
            name = written.gsub(/\s+/, "")
            return name.delete_prefix("::").then { |n| known?(n) ? n : nil } if name.start_with?("::")

            nesting = cls.split("::")[0...-1]
            nesting.size.downto(0).each do |i|
              candidate = (nesting[0, i] + [name]).join("::")
              return candidate if known?(candidate)
            end
            nil
          end

          def known?(name)
            known_classes.include?(name)
          end

          def known_classes
            @known_classes ||= Set.new(@table.classes.keys) |
                               Set.new(@table.ancestry.keys) |
                               Set.new(@table.ancestry.values)
          end
        end
      end
    end
  end
end
