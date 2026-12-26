# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # What a method's callers prove about its parameters.
          #
          # `notify(customer)` called only as `notify(order.customer)` and
          # `notify(Customer.find(id))` makes `customer` a Customer inside
          # `notify`. A parameter is typed only when we can see EVERY caller
          # and every caller proved the same type:
          #
          #   - each call the pass resolved to the method was typed argument by
          #     argument; one argument that proves nothing leaves the parameter
          #     unknown, a literal `nil` proves nothing either way
          #   - a method someone could call where we cannot look gets nothing:
          #     an entrypoint (the framework calls it), a name some call site
          #     left unresolved or made outside a method body, a name written
          #     as a symbol (`send(:x)`, `before_action :x`, `alias_method`) or
          #     in a view template, a name a `super` call forwards to, and a
          #     method a framework probe reached under another name
          #     (`perform_async` running `perform` with re-shaped arguments)
          #   - a call that cannot match the parameter list, or a method
          #     defined twice with different parameters, gets nothing
          #
          # One collector per resolution round; #types is read after the round.
          class ParameterEvidence
            # @param hidden_names [Set<String>] method names called from places
            #   the pass cannot attribute (UnseenCallers)
            # @param entrypoints [Enumerable<String>] fq symbols the framework calls
            def initialize(hidden_names:, entrypoints:)
              @hidden_names = hidden_names.dup
              @blocked = entrypoints.to_set
              @signatures = {}
              @calls = Hash.new { |h, k| h[k] = [] }
            end

            # @param fq [String] the method's fq symbol
            # @param params [Prism::ParametersNode, nil]
            def define(fq, params)
              signature = ParameterSignature.of(params)
              prior = @signatures[fq]
              @blocked << fq if prior && prior != signature
              @signatures[fq] = signature
            end

            # A call the pass resolved to these methods by their own name.
            # @param args [CallArguments]
            def call(fqs, args)
              fqs.each { |fq| @calls[fq] << args }
            end

            # A call that reached these methods some other way.
            def opaque_call(fqs)
              @blocked.merge(fqs)
            end

            # A call named `name` whose target we do not know.
            def unseen_caller(name)
              @hidden_names << name
            end

            # @return [Hash{String => Hash{String => ReceiverType}}]
            def types
              @calls.each_with_object({}) do |(fq, calls), acc|
                next if hidden?(fq)

                signature = @signatures[fq] or next
                typed = agreed_types(signature, calls)
                acc[fq] = typed unless typed.empty?
              end
            end

            private

            def hidden?(fq)
              @blocked.include?(fq) || @hidden_names.include?(fq.split(/[#.]/).last)
            end

            def agreed_types(signature, calls)
              bindings = calls.map { |args| signature.bind(args) }
              return {} if bindings.any?(&:nil?)

              signature.names.each_with_object({}) do |name, acc|
                type = agreed(bindings.map { |b| b[name] })
                acc[name] = type if type
              end
            end

            def agreed(entries)
              proven = entries.reject { |e| e == ParameterSignature::OMITTED_NIL }
              return nil if proven.empty? || proven.any?(&:nil?)

              first = proven.first
              return nil unless proven.all? { |t| t.fq == first.fq && t.lookup == first.lookup }

              as_parameter(first, exact: proven.all?(&:exact),
                                  evidence: Evidence.weakest(*proven.map(&:evidence)))
            end

            # The caller's `self` is, to the callee, an instance of that class.
            def as_parameter(type, exact:, evidence:)
              lookup = type.lookup == :enclosing_class ? :inherited_instance : type.lookup
              ReceiverType.new(fq: type.fq, lookup: lookup, via: :caller_argument,
                               exact: exact && lookup == type.lookup, self_bound: false, evidence: evidence)
            end
          end
        end
      end
    end
  end
end
