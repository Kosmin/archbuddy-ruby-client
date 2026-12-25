# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # A method's parameter list, and which argument of a call lands in
          # which parameter.
          #
          # Positional arguments are matched only when the list has no `*rest`,
          # no parameters after it and no `...`; otherwise every positional
          # parameter is unknown. An optional parameter the call leaves out
          # takes its default: `nil` proves nothing either way, any other
          # default is a value we do not type, so the parameter is unknown.
          class ParameterSignature
            OMITTED_NIL = CallArguments::NIL_ARGUMENT

            Slot = Struct.new(:name, :required, :nil_default, keyword_init: true)

            # @param params [Prism::ParametersNode, nil]
            def self.of(params)
              return new([], [], {}, false, true) if params.nil?

              requireds = params.requireds.map { |p| slot(p, required: true) }
              optionals = params.optionals.map { |p| slot(p, required: false) }
              keywords = params.keywords.to_h do |p|
                s = slot(p, required: p.is_a?(Prism::RequiredKeywordParameterNode))
                [s.name, s]
              end
              forwarding = params.keyword_rest.is_a?(Prism::ForwardingParameterNode)
              fixed = params.rest.nil? && params.posts.empty? && !forwarding
              takes_keywords = !keywords.empty? ||
                               (params.keyword_rest && !params.keyword_rest.is_a?(Prism::NoKeywordsParameterNode))
              new(requireds, optionals, keywords, takes_keywords, fixed)
            end

            def self.slot(param, required:)
              name = param.respond_to?(:name) && param.name ? param.name.to_s : nil
              nil_default = !required && param.respond_to?(:value) && param.value.is_a?(Prism::NilNode)
              Slot.new(name: name, required: required, nil_default: nil_default)
            end

            def initialize(requireds, optionals, keywords, takes_keywords, fixed)
              @requireds = requireds
              @optionals = optionals
              @keywords = keywords
              @takes_keywords = takes_keywords
              @fixed = fixed
            end

            def names
              (@requireds + @optionals).filter_map(&:name) + @keywords.keys
            end

            # Same parameters in the same places (a method defined twice).
            def ==(other)
              other.is_a?(ParameterSignature) && shape == other.shape
            end

            # @param args [CallArguments]
            # @return [Hash{String => Object}, nil] parameter name => the
            #   argument's entry, nil for a parameter nothing proves; nil when
            #   the call cannot match this list (the resolution is suspect)
            def bind(args)
              positional = args.positional&.dup
              keywords = args.keywords
              unless @takes_keywords
                positional&.push(nil) if keywords
                keywords = nil
              end
              bound = bind_positional(positional) or return nil
              bind_keywords(keywords, bound)
            end

            protected

            def shape
              [@requireds, @optionals, @keywords, @takes_keywords, @fixed]
            end

            private

            def bind_positional(args)
              slots = @requireds + @optionals
              return slots.to_h { |s| [s.name, nil] } if args.nil? || !@fixed
              return nil if args.size < @requireds.size || args.size > slots.size

              slots.each_with_index.to_h do |s, i|
                [s.name, i < args.size ? args[i] : omitted(s)]
              end
            end

            def bind_keywords(keywords, bound)
              @keywords.each do |name, s|
                bound[name] =
                  if keywords == :unknown then nil
                  elsif keywords&.key?(name) then keywords[name]
                  elsif s.required then return nil
                  else omitted(s)
                  end
              end
              bound.delete(nil) # destructured `(a, b)` parameters have no name
              bound
            end

            def omitted(slot)
              slot.nil_default ? OMITTED_NIL : nil
            end
          end
        end
      end
    end
  end
end
