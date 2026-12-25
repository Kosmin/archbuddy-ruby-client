# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# A block that iterates a relation receives one record of its model:
# `Order.where(paid: true).each { |order| order.refund }` makes `order` an
# Order inside the block.
RSpec.describe "Block parameters typed from the relation they iterate" do
  let(:config) { Archbuddy::Collect::Config.new(language: "ruby") }

  def collect(files)
    Dir.mktmpdir do |dir|
      files.each do |rel, src|
        FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
        File.write(File.join(dir, rel), src)
      end
      Archbuddy::Collect::Anonymizer.new(
        Archbuddy::Collect::Registry.for("ruby").new(dir, config).collect,
        tool: "archbuddy test", adapter: "ruby"
      ).call
    end
  end

  def callees(result, from)
    ids = result.id_map["ids"]
    from_id = ids.find { |_i, d| d["symbol"] == from }&.first
    result.graph["edges"].select { |e| e["from"] == from_id }.map { |e| ids.dig(e["to"], "symbol") }.sort
  end

  let(:order) do
    <<~RUBY
      class Order < ApplicationRecord
        def refund
          1
        end
      end
    RUBY
  end

  def sweep(body)
    { "app/models/order.rb" => order, "app/sweeper.rb" => <<~RUBY }
      class Sweeper
        def run
          #{body.gsub("\n", "\n    ")}
        end

        def settle(order)
          order.refund
        end
      end
    RUBY
  end

  it "types the record a relation passes to `each`" do
    result = collect(sweep("Order.where(paid: true).each { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).to include("Order#refund")
  end

  it "types the record when the relation was first stored in a local" do
    result = collect(sweep("orders = Order.where(paid: true).order(:id)\norders.each { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).to include("Order#refund")
  end

  it "types the first parameter when the block takes more" do
    result = collect(sweep("Order.all.each_with_index { |order, i| order.refund }"))

    expect(callees(result, "Sweeper#run")).to include("Order#refund")
  end

  it "types a numbered parameter" do
    result = collect(sweep("Order.where(paid: true).map { _1.refund }"))

    expect(callees(result, "Sweeper#run")).to include("Order#refund")
  end

  it "types the record a model's own batch iterator passes" do
    result = collect(sweep("Order.find_each { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).to include("Order#refund")
  end

  it "does not type a block on the bare model for a verb that is not an ORM method" do
    result = collect(sweep("Order.each { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).not_to include("Order#refund")
  end

  it "does not type a block after a verb that leaves the relation" do
    result = collect(sweep("Order.where(paid: true).pluck(:id).each { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).not_to include("Order#refund")
  end

  it "does not type a block on a verb that does not pass records" do
    result = collect(sweep("Order.where(paid: true).in_batches { |order| order.refund }"))

    expect(callees(result, "Sweeper#run")).not_to include("Order#refund")
  end

  it "drops the type when the block reassigns the parameter" do
    result = collect(sweep("Order.all.each { |order| order = order.parent\n order.refund }"))

    expect(callees(result, "Sweeper#run")).not_to include("Order#refund")
  end

  it "keeps the type to the block: the same name after it is the method's own" do
    result = collect(sweep("order = nil\nOrder.all.each { |order| order }\norder.refund"))

    expect(callees(result, "Sweeper#run")).not_to include("Order#refund")
  end

  it "lets a typed block parameter prove a method's parameter" do
    result = collect(sweep("Order.where(paid: true).each { |order| settle(order) }"))

    expect(callees(result, "Sweeper#settle")).to eq(["Order#refund"])
  end
end
