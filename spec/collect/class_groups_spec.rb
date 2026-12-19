# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# The graph's `classes` section: for each class, the nodes that run when it is
# `self`, split into its own methods and what it inherits or includes, each
# inherited method as the body that runs for that class when it has several.
RSpec.describe "Class groups in the graph" do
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

  # { class symbol => { "parent" => symbol, "own" => [symbols], "inherited" => [symbols] } }
  def groups(result)
    ids = result.id_map["ids"]
    name = ->(id) { ids.dig(id, "symbol") }
    result.graph.fetch("classes", []).to_h do |row|
      [name.(row["id"]), { "parent" => row["parent"] && name.(row["parent"]),
                          "own" => row["own"].map(&name).sort, "inherited" => row["inherited"].map(&name).sort }]
    end
  end

  let(:base) do
    <<~RUBY
      class Base
        def render
          kind
        end

        def kind
          1
        end

        def self.build
          new
        end
      end
    RUBY
  end

  it "splits a subclass's own methods from the ones it inherits" do
    result = collect("app/base.rb" => base, "app/a.rb" => "class A < Base\n  def extra\n    1\n  end\nend\n")

    expect(groups(result)["A"]).to eq("parent" => "Base", "own" => ["A#extra"],
                                      "inherited" => ["Base#kind", "Base#render", "Base.build"])
    expect(groups(result)["Base"]["parent"]).to be_nil
  end

  it "counts an override as the subclass's own, not the method it replaces" do
    result = collect("app/base.rb" => base, "app/a.rb" => "class A < Base\n  def kind\n    2\n  end\nend\n")

    expect(groups(result)["A"]["own"]).to include("A#kind")
    expect(groups(result)["A"]["inherited"]).not_to include("Base#kind")
  end

  it "uses the body an inherited method runs for this class" do
    result = collect("app/base.rb" => base, "app/a.rb" => "class A < Base\n  def kind\n    2\n  end\nend\n")

    expect(groups(result)["A"]["inherited"]).to include("Base#render [self: A]")
    expect(groups(result)["Base"]["own"]).to include("Base#render [self: Base]")
  end

  it "counts a method from an included module as inherited" do
    result = collect(
      "app/helpers.rb" => "module Helpers\n  def help\n    1\n  end\nend\n",
      "app/a.rb" => "class A\n  include Helpers\n\n  def run\n    help\n  end\nend\n"
    )

    expect(groups(result)["A"]).to include("own" => ["A#run"], "inherited" => ["Helpers#help"])
  end
end
