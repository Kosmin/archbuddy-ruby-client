# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # `order.customer` — a model association, typed from what boot
            # reflection recorded the association points to (Reflect::Associations).
            #
            # The app states the target in one line (`belongs_to :customer`,
            # often with the class inferred from the name), and the reader
            # method is generated, so nothing in `Order`'s source says what
            # `customer` returns. Reflection asked the framework, which knows.
            #
            # One record (`belongs_to`, `has_one`) is an instance of the target,
            # possibly a subclass of it; a collection (`has_many`) is a relation
            # of the target, which ORM verbs carry on from (RelationVerb). A
            # polymorphic association, or one whose class did not load, has no
            # recorded target and proves nothing.
            class Association
              # @param type_of [#call] ctx -> ReceiverType or nil
              def initialize(table, type_of:)
                @table = table
                @type_of = type_of
              end

              def type_of(ctx)
                hop = ctx.receiver
                return nil unless hop.is_a?(Prism::CallNode) && hop.arguments.nil? && hop.block.nil?

                owner = owner_type(ctx, hop) or return nil
                assoc = @table.association(owner.fq, hop.name.to_s)
                return nil unless assoc&.target

                ReceiverType.new(fq: assoc.target, lookup: assoc.collection ? :relation : :inherited_instance,
                                 via: :association, exact: false, self_bound: false, evidence: owner.evidence)
              end

              private

              # The type of the object the association is read from: an
              # instance, never a class or a relation.
              def owner_type(ctx, hop)
                inner = ctx.dup
                inner.receiver = hop.receiver
                inner.name = hop.name
                inner.node = hop
                t = @type_of.call(inner)
                t if t && %i[enclosing_class declared_instance inherited_instance].include?(t.lookup)
              end
            end
          end
        end
      end
    end
  end
end
