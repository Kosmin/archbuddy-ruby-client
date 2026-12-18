# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# A base-class method whose calls on `self` reach subclass overrides runs a
# different body per subclass — and the SAME subclass for every call in it.
# Each distinct body gets a node, and the method becomes the choice between
# them, so its cost counts "one of the subclasses", never a mix of two.
RSpec.describe "Per-subclass bodies for calls on self" do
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

  def id(result, sym)
    result.id_map["ids"].find { |_i, d| d["symbol"] == sym }&.first
  end

  def sym(result, node_id)
    result.id_map["ids"].dig(node_id, "symbol")
  end

  def callees(result, from)
    result.graph["edges"].select { |e| e["from"] == id(result, from) }.map { |e| sym(result, e["to"]) }.sort
  end

  def flow(result, from)
    result.graph["nodes"].find { |n| n["id"] == id(result, from) }["flow"]
  end

  def symbols(result)
    result.id_map["ids"].values.map { |d| d["symbol"] }
  end

  let(:family) do
    {
      "app/base.rb" => <<~RUBY,
        class Base
          def run
            render
          end

          def render
            title
            body
          end

          def title
            1
          end

          def body
            2
          end
        end
      RUBY
      "app/a.rb" => <<~RUBY,
        class A < Base
          def title
            3
          end
        end
      RUBY
      "app/b.rb" => <<~RUBY,
        class B < Base
          def title
            4
          end

          def body
            5
          end
        end
      RUBY
      "app/c.rb" => <<~RUBY
        class C < Base
          def unrelated
            6
          end
        end
      RUBY
    }
  end

  it "gives the method one node per distinct body and makes it their choice" do
    result = collect(family)

    expect(callees(result, "Base#render")).to eq(
      ["Base#render [self: A]", "Base#render [self: B]", "Base#render [self: Base]"]
    )
    expect(flow(result, "Base#render").first).to eq("alt")
    expect(flow(result, "Base#render").drop(1).map(&:first)).to all(eq("call"))
  end

  it "binds every self call in a body to the same subclass — never a mix" do
    result = collect(family)

    expect(callees(result, "Base#render [self: A]")).to eq(["A#title", "Base#body"])
    expect(callees(result, "Base#render [self: B]")).to eq(["B#body", "B#title"])
    expect(callees(result, "Base#render [self: Base]")).to eq(["Base#body", "Base#title"])
  end

  it "merges a subclass that overrides nothing the method calls into the class's own body" do
    expect(symbols(collect(family))).not_to include(a_string_including("[self: C]"))
  end

  it "carries the binding through a nested self call" do
    result = collect(family)

    expect(callees(result, "Base#run [self: A]")).to eq(["Base#render [self: A]"])
    expect(callees(result, "Base#run [self: Base]")).to eq(["Base#render [self: Base]"])
  end

  it "gives no body to a subclass that overrides the method itself" do
    files = family.merge("app/d.rb" => <<~RUBY)
      class D < Base
        def render
          7
        end
      end
    RUBY
    expect(symbols(collect(files))).not_to include("Base#render [self: D]")
  end

  it "reaches a method only subclasses define (an abstract template method)" do
    result = collect(
      "app/shape.rb" => <<~RUBY,
        class Shape
          def describe
            sides
          end
        end
      RUBY
      "app/square.rb" => <<~RUBY
        class Square < Shape
          def sides
            4
          end
        end
      RUBY
    )

    expect(callees(result, "Shape#describe [self: Square]")).to eq(["Square#sides"])
  end

  it "finds a subclass whose superclass is written relative to its module" do
    result = collect(
      "app/billing/plan.rb" => <<~RUBY,
        module Billing
          class Plan
            def renew
              discount
            end

            def discount
              1
            end
          end
        end
      RUBY
      "app/billing/annual.rb" => <<~RUBY
        module Billing
          class Annual < Plan
            def discount
              2
            end
          end
        end
      RUBY
    )

    expect(callees(result, "Billing::Plan#renew [self: Billing::Annual]")).to eq(["Billing::Annual#discount"])
  end

  it "leaves calls on other receivers alone" do
    result = collect(family.merge("app/report.rb" => <<~RUBY))
      class Report
        def call(other)
          other.title
        end
      end
    RUBY
    expect(symbols(result)).not_to include(a_string_including("Report#call [self:"))
  end

  it "keeps a method without subclass overrides exactly as it was" do
    result = collect(
      "app/solo.rb" => <<~RUBY
        class Solo
          def a
            b
          end

          def b
            1
          end
        end
      RUBY
    )

    expect(symbols(result)).not_to include(a_string_including("[self:"))
    expect(flow(result, "Solo#a")).to eq(["call", id(result, "Solo#b")])
  end
end
