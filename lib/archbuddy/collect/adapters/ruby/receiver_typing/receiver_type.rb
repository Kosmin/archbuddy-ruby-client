# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # What a strategy PROVED about a call's receiver: the class it is, and
          # how a method should be looked up on it.
          #
          #   fq     => the class's fully-qualified name ("Billing::Invoice")
          #   lookup => which Dispatch lookup applies, named by what the receiver
          #             is rather than by who proved it:
          #               :enclosing_class    the call's own class (`foo`, `self.foo`)
          #               :class_object       the class itself (`Invoice.foo`)
          #               :declared_instance  an instance whose type was declared in
          #                                   this method or class (`x = Invoice.new`)
          #               :inherited_instance an instance found by walking ancestors
          #               :relation           a query over the class's records
          #                                   (`order.line_items`): ORM verbs are
          #                                   database operations, other names its
          #                                   class methods and scopes
          #   via    => the strategy that proved it; names the resolution tier
          #             where the lookup has no fixed tier of its own
          #   exact  => true when the receiver is exactly this class (a
          #             constant, `Foo.new`, an observed type); false when it
          #             may be an instance of a SUBCLASS (`self` in a base
          #             class, a record a query returned), so a subclass's
          #             override may run instead
          #   self_bound => true when the receiver is the calling method's own
          #             `self` (or `self.class`). Every such call in one body
          #             runs on the same object, so subclass overrides are
          #             bound per body (SubclassVariants), never per call.
          #   evidence => nil when proven from source; :observed when it rests on
          #             a type seen while the code ran; :asserted when it rests
          #             on a type an agent or a person recorded (TypeRecords)
          ReceiverType = Struct.new(:fq, :lookup, :via, :exact, :self_bound, :evidence, keyword_init: true)

          class ReceiverType
            # A type recorded rather than proven (Collect::TypeRecords::Record):
            # an instance of the class, or a relation of the model.
            def self.recorded(record, via:)
              new(fq: record.fq, lookup: record.relation ? :relation : :inherited_instance, via: via,
                  exact: false, self_bound: false, evidence: record.evidence)
            end
          end

          # How a fact is known. A type derived from other types is only as
          # strong as the weakest of them; an edge many call sites share is as
          # strong as the strongest of its sites.
          module Evidence
            RANK = { nil => 0, observed: 1, asserted: 2 }.freeze

            def self.weakest(*evidence)
              evidence.max_by { |e| RANK.fetch(e) }
            end

            def self.strongest(evidence)
              evidence.min_by { |e| RANK.fetch(e) }
            end
          end
        end
      end
    end
  end
end
