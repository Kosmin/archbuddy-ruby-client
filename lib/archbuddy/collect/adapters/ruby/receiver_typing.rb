# frozen_string_literal: true

# Receiver typing: which class a call's receiver is, and which method that
# makes the call run. Used by RubyResolver's typed-receiver tier.
#
#   receiver_type.rb   the value a strategy proves
#   strategies/        one file per way of proving a type
#   typer.rb           the ordered registry — the only place strategies meet
#   return_types.rb    what an app method returns, proven by the same strategies
#   dispatch.rb        proven type + name -> the method that runs
#   parameter_*.rb     what a method's callers prove about its parameters
#   block_elements.rb  the record a block receives when it iterates a relation
require_relative "receiver_typing/receiver_type"
require_relative "receiver_typing/strategies/enclosing_class"
require_relative "receiver_typing/strategies/constant_receiver"
require_relative "receiver_typing/strategies/orm_chain"
require_relative "receiver_typing/strategies/known_variable"
require_relative "receiver_typing/strategies/observed_at_runtime"
require_relative "receiver_typing/local_scope"
require_relative "receiver_typing/strategies/assigned_local"
require_relative "receiver_typing/strategies/association"
require_relative "receiver_typing/strategies/relation_verb"
require_relative "receiver_typing/strategies/chain_hop"
require_relative "receiver_typing/strategies/recorded_instance_variable"
require_relative "receiver_typing/return_types"
require_relative "receiver_typing/typer"
require_relative "receiver_typing/dispatch"
require_relative "receiver_typing/call_arguments"
require_relative "receiver_typing/parameter_signature"
require_relative "receiver_typing/parameter_evidence"
require_relative "receiver_typing/unseen_callers"
require_relative "receiver_typing/block_elements"
require_relative "receiver_typing/type_questions"
