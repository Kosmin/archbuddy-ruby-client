# frozen_string_literal: true

require "spec_helper"
require "archbuddy/reflect"
require "archbuddy/reflect/association_probe"

# The association section of the boot manifest: written inside the target app
# by association_probe.rb, read back by Reflect::Associations.
RSpec.describe "Reflected associations" do
  describe ArchbuddyAssociationProbe do
    reflection = Struct.new(:name, :macro, :klass, :poly) do
      def polymorphic? = poly
      def collection? = macro == :has_many
    end

    let(:customer) { Class.new { def self.name = "Customer" } }
    let(:order) do
      target = customer
      Class.new do
        define_singleton_method(:name) { "Order" }
        define_singleton_method(:reflect_on_all_associations) do
          [reflection.new(:customer, :belongs_to, target, false),
           reflection.new(:items, :has_many, nil, false).tap { |r| def r.klass = raise(NameError, "Item") },
           reflection.new(:owner, :belongs_to, nil, true)]
        end
      end
    end

    it "records each association's macro and the class its records are" do
      rows = described_class.capture([order, customer])["Order"]

      expect(rows["customer"]).to eq("macro" => "belongs_to", "collection" => false,
                                     "polymorphic" => false, "target" => "Customer")
    end

    it "records no target when the framework cannot name one" do
      rows = described_class.capture([order])["Order"]

      expect(rows["items"]).to include("collection" => true)
      expect(rows["items"]).not_to have_key("target")
      expect(rows["owner"]).to include("polymorphic" => true)
      expect(rows["owner"]).not_to have_key("target")
    end

    # Some framework classes answer `respond_to?` by building an instance,
    # which raises for an abstract one. Asking that class must not cost the
    # other models their facts.
    it "is not stopped by a class whose respond_to? raises" do
      touchy = Class.new { def self.respond_to_missing?(*) = raise("abstract") }

      expect(described_class.capture([touchy, order]).keys).to eq(["Order"])
    end
  end

  describe Archbuddy::Reflect::Associations do
    it "reads rows and skips malformed ones" do
      table = described_class.from_manifest(
        "associations" => {
          "Order" => { "customer" => { "macro" => "belongs_to", "target" => "Customer" },
                       "bad" => "not a hash" },
          "Broken" => []
        }
      )

      expect(table.size).to eq(1)
      expect(table.fetch("Order", "customer").target).to eq("Customer")
      expect(table.fetch("Order", "bad")).to be_nil
    end

    it "is empty for a manifest from an older probe" do
      expect(described_class.from_manifest("methods" => [])).to be_empty
    end
  end
end
