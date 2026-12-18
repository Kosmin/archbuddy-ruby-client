# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # Given a PROVEN receiver type and a method name, which method runs?
          #
          # Knows nothing about how the type was proved — only what kind of
          # receiver it is (ReceiverType#lookup) and whether it may be a
          # subclass instance (ReceiverType#exact). NEVER fabricates: an edge is
          # emitted only for a method node the symbol table holds, or a crossing
          # reflection proves; otherwise nil and the resolver moves on.
          class Dispatch
            def initialize(table, reflection: nil)
              @table = table
              # OPTIONAL boot-reflection method table. nil when reflection did
              # not run (it is an ENRICHMENT, never a prerequisite).
              @reflection = reflection
            end

            # @param type [ReceiverType]
            # @param name [String]
            # @return [RubyResolver::Resolution, nil]
            def resolve(type, name)
              case type.lookup
              when :enclosing_class    then on_enclosing_class(type.fq, name)
              when :class_object       then on_class_object(type.fq, name)
              when :declared_instance  then on_declared_instance(type.fq, name)
              when :inherited_instance then on_inherited_instance(type, name)
              end
            end

            private

            # `tax` inside `Invoice#total` -> Invoice#tax.
            #
            # Then the static ANCESTOR CHAIN — superclasses and the modules they
            # include. Asking only whether the enclosing class parsed the method
            # itself left `include Segmentation::Snowflake` followed by a bare
            # `snowflake_client` resolving to nothing: measured on a real
            # service, 506 of the 920 call sites where real complexity could
            # still be hiding, and not one of them has its target on the calling
            # class. This is a PROOF (literal `include`/`<` in parsed source), so
            # it comes before the reflection enrichment, which is keyed by owner
            # and cannot see an inherited method at all.
            #
            # Last, BOOT REFLECTION: an inherited, mixed-in or macro-generated
            # target the static table missed — the largest structured unresolved
            # bucket on a real service (4,517 `self` sites).
            def on_enclosing_class(fq, name)
              instance_fq  = "#{fq}##{name}"
              singleton_fq = "#{fq}.#{name}"
              return edge(:self_instance, instance_fq)   if @table.method?(instance_fq)
              return edge(:self_singleton, singleton_fq) if @table.method?(singleton_fq)

              ancestor_fq = @table.ancestor_method_fq(fq, name)
              return edge(:self_ancestor, ancestor_fq) if ancestor_fq

              reflect_crossing(fq, name, :reflect_self)
            end

            # `Invoice.where` on a model is a database operation; otherwise the
            # class method, then the instance form (`Klass.call` running
            # `Klass#call`), then a reflection-proven crossing — the constant is
            # a known class but the method is inherited, mixed in or
            # macro-generated.
            def on_class_object(fq, name)
              db_op = db_op(fq, name, :db_op_const_receiver)
              return db_op if db_op

              singleton_fq = "#{fq}.#{name}"
              instance_fq  = "#{fq}##{name}"
              return edge(:const_singleton, singleton_fq) if @table.method?(singleton_fq)
              return edge(:const_instance, instance_fq)    if @table.method?(instance_fq)

              reflect_crossing(fq, name, :reflect_const)
            end

            # `x = Invoice.new; x.where` is a database operation, NOT a
            # fabricated edge. `.new` yields an INSTANCE, so the instance form
            # is preferred; the class-method form is resolved for completeness.
            #
            # Then reflection: the type is PROVABLE but the method is not in the
            # parsed table. This is the ActiveRecord ASSOCIATION path —
            # `order.line_items` on a typed LOCAL receiver. Measured on a real
            # service: 69 relations existed in the manifest and produced ZERO
            # db_op nodes until this lookup existed.
            def on_declared_instance(fq, name)
              db_op = db_op(fq, name, :db_op_typed_receiver)
              return db_op if db_op

              instance_fq  = "#{fq}##{name}"
              singleton_fq = "#{fq}.#{name}"
              return edge(:typed_instance, instance_fq)   if @table.method?(instance_fq)
              return edge(:typed_singleton, singleton_fq) if @table.method?(singleton_fq)

              reflect_crossing(fq, name, :reflect_typed)
            end

            # The instance's own method or one it inherits; the tier names the
            # strategy that proved the type.
            def on_inherited_instance(type, name)
              target = @table.ancestor_method_fq(type.fq, name) or return nil

              edge(type.via, target)
            end

            # A database operation when the class is a known ActiveRecord model
            # and the profile lists the verb. AR/Looker/Snowflake are not
            # special-cased: the branch fires only via active_record_class?.
            def db_op(fq, name, tier)
              return nil unless @table.active_record_class?(fq) && profile.orm_method?(name)

              RubyResolver::Resolution.new(
                tier: tier, action: :external,
                target_fq: "#{fq}.#{name}", kind: "db_op",
                cco_role: profile.orm_role(name)
              )
            end

            # Boot-reflection crossing lookup. Returns a Resolution ONLY for a
            # PROVEN crossing — a method owned by `cls` whose definition lives
            # outside the project tree — or an in-app method reflection located.
            # Never infers from the name, and returns nil when reflection did
            # not run.
            #
            # A relation (has_many/belongs_to) crosses to the DATABASE and is
            # typed db_op. Any other gem-defined method is a crossing whose
            # channel is unknown, which is precisely what "exit" says.
            def reflect_crossing(cls, name, tier)
              return nil unless @reflection && cls

              fact = @reflection.fact(cls, name)
              return nil unless fact

              return reflect_exit(fact, cls, name, tier) if fact.proven_crossing?

              reflect_internal(fact, tier)
            end

            # The method is owned by the class but DEFINED INSIDE the project: a
            # real in-app edge, not a crossing. Measured on a real service, 8,549
            # self-call sites (25% of ALL call sites) resolve this way. The edge
            # is emitted ONLY when the defining owner's method node exists in the
            # symbol table: reflection says WHERE the method lives; it never
            # licenses inventing a node that was never parsed.
            def reflect_internal(fact, tier)
              target = fact.target_fq
              return nil if target.nil?
              return nil unless @table.method?(target)

              edge(:"#{tier}_internal", target)
            end

            def reflect_exit(fact, cls, name, tier)
              RubyResolver::Resolution.new(
                tier: tier, action: :external,
                target_fq: "#{cls}##{name}",
                kind: fact.relation? ? "db_op" : "external",
                egress_category: fact.relation? ? nil : :exit
              )
            end

            def edge(tier, target_fq)
              RubyResolver::Resolution.new(tier: tier, action: :edge, target_fq: target_fq, kind: nil)
            end

            def profile
              @table.profile
            end
          end
        end
      end
    end
  end
end
