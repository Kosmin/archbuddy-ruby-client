# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "json"
require "yaml"

# Types archbuddy cannot prove from source can be recorded: by an agent or a
# person in `.archbuddy/types.yml`, or by a test-run recorder under
# `.archbuddy/.cache/observed/`. A record types the parameter, return value or
# instance variable it names while that code is unchanged, and every edge that
# rests on it says how it is known.
RSpec.describe "Recorded types" do
  let(:config) { Archbuddy::Collect::Config.new(language: "ruby") }

  let(:sources) do
    {
      "app/models/notice.rb" => <<~RUBY,
        class Notice
          def deliver
            render
          end

          def render
            1
          end
        end
      RUBY
      "app/mailer.rb" => <<~RUBY
        class Mailer
          def ring(notice)
            notice.deliver
          end

          def relay
            current.deliver
          end

          def current
            lookup_somewhere
          end

          def flush
            @notice.deliver
          end
        end
      RUBY
    }
  end

  def digest_of_def(src, name)
    node = Prism.parse(src).value.breadth_first_search { |n| n.is_a?(Prism::DefNode) && n.name == name }
    Archbuddy::Collect::TypeRecords.digest(node.slice)
  end

  def record(slot, type: "Notice", digest: nil, file: "app/mailer.rb")
    name = slot["param"] ? :ring : :current
    { "type" => type, "file" => file,
      "digest" => digest || (slot["ivar"] ? Archbuddy::Collect::TypeRecords.digest(sources[file]) :
                                             digest_of_def(sources[file], name)) }.merge(slot)
  end

  def collect(asserted: [], observed: nil)
    Dir.mktmpdir do |dir|
      sources.each do |rel, src|
        FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
        File.write(File.join(dir, rel), src)
      end
      FileUtils.mkdir_p(File.join(dir, ".archbuddy", ".cache", "observed"))
      File.write(File.join(dir, ".archbuddy", "types.yml"), YAML.dump("types" => asserted)) unless asserted.empty?
      if observed
        File.write(File.join(dir, ".archbuddy", ".cache", "observed", "1.json"), JSON.dump("types" => observed))
      end
      adapter = Archbuddy::Collect::Registry.for("ruby").new(dir, config)
      result = adapter.collect
      [Archbuddy::Collect::Anonymizer.new(result, tool: "archbuddy test", adapter: "ruby").call, result]
    end
  end

  def edges_from(anon, from)
    ids = anon.id_map["ids"]
    from_id = ids.find { |_i, d| d["symbol"] == from }&.first
    anon.graph["edges"].select { |e| e["from"] == from_id }
        .to_h { |e| [ids.dig(e["to"], "symbol"), e["provenance"]] }
  end

  let(:param) { { "method" => "Mailer#ring", "param" => "notice" } }
  let(:returns) { { "method" => "Mailer#current", "returns" => true } }
  let(:ivar) { { "class" => "Mailer", "ivar" => "@notice" } }

  it "types a parameter, a return value and an instance variable, labelled asserted_type" do
    anon, = collect(asserted: [record(param), record(returns), record(ivar)])

    expect(edges_from(anon, "Mailer#ring")).to include("Notice#deliver" => "asserted_type")
    expect(edges_from(anon, "Mailer#relay")).to include("Notice#deliver" => "asserted_type")
    expect(edges_from(anon, "Mailer#flush")).to include("Notice#deliver" => "asserted_type")
  end

  it "ignores a record made against code that has since changed" do
    anon, = collect(asserted: [record(param, digest: "0" * 64)])

    expect(edges_from(anon, "Mailer#ring")).not_to have_key("Notice#deliver")
  end

  it "ignores a slot whose records name two classes" do
    anon, = collect(asserted: [record(param)],
                    observed: [record(param).except("type").merge("types" => { "Alarm" => 3 })])

    expect(edges_from(anon, "Mailer#ring")).not_to have_key("Notice#deliver")
  end

  it "labels an edge observed_type when a test run saw the type, and drops NilClass" do
    anon, = collect(observed: [record(param).except("type").merge("types" => { "Notice" => 4, "NilClass" => 1 })])

    expect(edges_from(anon, "Mailer#ring")).to include("Notice#deliver" => "observed_type")
  end

  it "keeps an edge unlabelled when any call site on it is proven from source" do
    sources["app/mailer.rb"] = sources["app/mailer.rb"].sub("notice.deliver", "notice.deliver\n    Notice.new.deliver")
    anon, = collect(asserted: [record(param)])

    expect(edges_from(anon, "Mailer#ring")).to include("Notice#deliver" => nil)
  end

  it "does not ask about a receiver it already knows: that call misses for another reason" do
    sources["app/mailer.rb"] = sources["app/mailer.rb"].sub("notice.deliver", "fresh.relay\n  end\n\n  def fresh\n    Notice.new")
    _, result = collect
    asked = result.type_questions.map { |q| [q["kind"], q["method"] || q["class"]] }

    expect(asked).not_to include(["returns", "Mailer#fresh"])
    expect(result.type_questions.flat_map { |q| q["calls"] }).not_to include("relay")
  end

  it "asks only about calls that could add cost: a leaf name is not worth an answer" do
    sources["app/models/notice.rb"] = sources["app/models/notice.rb"].sub("    render\n", "    1\n")
    _, result = collect

    expect(result.type_questions).to eq([])
  end

  it "asks for the unknown types that block calls, with the digest an answer needs" do
    _, result = collect
    kinds = result.type_questions.map { |q| [q["kind"], q["method"] || q["class"], q["name"]] }

    expect(kinds).to include(["param", "Mailer#ring", "notice"], ["returns", "Mailer#current", nil],
                             ["ivar", "Mailer", "@notice"])
    asked = result.type_questions.find { |q| q["kind"] == "param" }
    expect(asked["digest"]).to eq(digest_of_def(sources["app/mailer.rb"], :ring))
    expect(asked["calls"]).to eq(["deliver"])
  end
end
