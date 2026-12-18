# frozen_string_literal: true

# STANDALONE ASSOCIATION PROBE — a framework-specific SECTION of the boot
# manifest, kept out of probe.rb on purpose.
#
# Runs inside the target application's process, like probe.rb, and depends on
# nothing but what that process already loaded: it never requires a framework,
# it asks the classes in front of it. Ruby 2.7 syntax, for the same reason.
#
# WHAT IT RECORDS: for each class that answers `reflect_on_all_associations`
# (ActiveRecord models), each association's TARGET CLASS. `order.customer` is
# a Customer, `order.line_items` a collection of LineItem — a fact the app
# states in one line and that no amount of reading `Order` alone reveals,
# because the method is generated and the target class is often inferred from
# the association's name.
#
# A target the framework itself cannot name — a polymorphic `belongs_to`, or a
# class that fails to load — is recorded with no target: unknown is absent,
# never guessed.
module ArchbuddyAssociationProbe
  module_function

  # @return [Hash{String=>Hash{String=>Hash}}] class => association => facts
  def capture(modules)
    modules.each_with_object({}) do |mod, acc|
      begin
        next unless model?(mod)

        name = ArchbuddyReflectProbe.safe_name(mod) or next
        rows = associations_of(mod)
        acc[name] = rows unless rows.empty?
      rescue StandardError
        next
      end
    end
  end

  # Asks the method table, not `respond_to?`: some framework classes answer
  # `respond_to?` by building an instance, which can raise (an abstract
  # Railtie does), and one such class must not cost every model its facts.
  def model?(mod)
    mod.is_a?(Class) && mod.singleton_class.method_defined?(:reflect_on_all_associations)
  end

  def associations_of(mod)
    mod.reflect_on_all_associations.each_with_object({}) do |r, rows|
      begin
        polymorphic = r.respond_to?(:polymorphic?) && r.polymorphic? ? true : false
        row = {
          "macro"      => r.macro.to_s,
          "collection" => r.respond_to?(:collection?) && r.collection? ? true : false,
          "polymorphic" => polymorphic
        }
        target = polymorphic ? nil : target_of(r)
        row["target"] = target if target
        rows[r.name.to_s] = row
      rescue StandardError
        next
      end
    end
  rescue StandardError
    {}
  end

  def target_of(reflection)
    ArchbuddyReflectProbe.safe_name(reflection.klass)
  rescue StandardError, LoadError
    nil
  end
end

ArchbuddyReflectProbe.add_section("associations") { |modules| ArchbuddyAssociationProbe.capture(modules) } if
  defined?(ArchbuddyReflectProbe) && ArchbuddyReflectProbe.respond_to?(:add_section)
