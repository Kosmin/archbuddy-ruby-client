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
          ReceiverType = Struct.new(:fq, :lookup, :via, :exact, :self_bound, keyword_init: true)
        end
      end
    end
  end
end
