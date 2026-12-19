# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # Which graph nodes run when a class is `self`: the per-class groups the
        # engine scores (log2 of the summed 2^bits of the members).
        #
        # A reader who opens `Notice` reads its OWN methods. What runs as a
        # Notice is more: every method it inherits from its superclasses and
        # includes from its modules, and where an inherited method calls
        # different code per subclass (SubclassVariants), the body that runs
        # for Notice in particular. That second set is the cost the class file
        # does not show, which is why each group keeps the two apart:
        #
        #   own        methods defined in the class (its own body of a method
        #              that varies by subclass, when it has one)
        #   inherited  methods it gets from superclasses and included modules,
        #              nearest definition first (Ruby's lookup order), each as
        #              the body that runs for this class when there is one
        #
        # Only nodes in the graph are members: a gem's method is an exit, not
        # code this application asks a reader to open. Families (a base class
        # and every subclass) are the engine's to fold from `parent`.
        module ClassGroups
          Group = Struct.new(:class_entry, :parent_entry, :own, :inherited, keyword_init: true)

          module_function

          # @param table [SymbolTable]
          # @param key_for_fq [Hash{String=>String}] method fq -> node key
          # @param body_for [Hash{Array(String,String)=>String}] [method fq, self
          #   class] -> body node key, for methods with several bodies
          # @return [Array<Group>]
          def build(table:, key_for_fq:, body_for:)
            by_owner = methods_by_owner(table)
            table.classes.each_value.filter_map do |entry|
              own, inherited = members(table, entry.fq_name, by_owner, key_for_fq, body_for)
              next if own.empty? && inherited.empty?

              parent = table.hierarchy.parent(entry.fq_name)
              Group.new(class_entry: entry, parent_entry: parent && table.class_for(parent),
                        own: own, inherited: inherited)
            end
          end

          # [own keys, inherited keys], each in lookup order, no repeats.
          def members(table, cls, by_owner, key_for_fq, body_for)
            own = []
            inherited = []
            seen = {}
            lookup_order(table, cls).each do |owner, singleton|
              (by_owner[[owner, singleton]] || []).each do |m|
                next if seen[[m.name, singleton]]

                seen[[m.name, singleton]] = true
                key = body_for[[m.fq_symbol, cls]] || key_for_fq[m.fq_symbol]
                next unless key

                (owner == cls ? own : inherited) << key
              end
            end
            [own.uniq, inherited.uniq - own]
          end

          # Where Ruby looks a name up for an instance of `cls`: the class, its
          # modules (last included first), then the same up the superclass
          # chain. Class methods walk the superclass chain only. A module's own
          # `include`s are not followed, the same limit as the resolver's.
          def lookup_order(table, cls)
            order = []
            seen = {}
            current = cls
            while current && !seen[current]
              seen[current] = true
              order << [current, false] << [current, true]
              entry = table.class_for(current)
              entry&.mixins&.reverse_each { |mod| order << [mod, false] }
              current = table.hierarchy.parent(current)
            end
            order
          end

          def methods_by_owner(table)
            table.methods.each_value.group_by { |m| [m.owner_fq, m.singleton ? true : false] }
          end
        end
      end
    end
  end
end
