# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "prism"

# Graph 1.9 `flow`: each method's use-case structure with every call left as a
# slot, so the engine can charge a callee only to the arms that call it.
RSpec.describe "Arm-aware flow (graph 1.9)" do
  pc = Archbuddy::Collect::Adapters::Ruby::PathCount

  def body_of(src)
    Prism.parse(src).value.statements.body.first.body
  end

  # A slot named `helper` is worth `worth`; every other call is worth 1.
  def total(src, worth)
    pc = Archbuddy::Collect::Adapters::Ruby::PathCount
    pc.evaluate(pc.expr(body_of(src))) { |site| site.name == :helper ? worth : 1 }.total
  end

  def case_src(arms, helper_arm: 0, after: "")
    lines = ["def m(k)", "  case k"]
    arms.times { |i| lines << "  when #{i} then #{i == helper_arm ? 'helper' : i}" }
    (lines + ["  end", after, "end"]).join("\n")
  end

  describe "PathCount.expr" do
    it "charges a callee only to the arm that calls it: 20 + 10 = 30 for 20 arms + fall-through" do
      expect(total(case_src(20), 10)).to eq(30)
    end

    it "multiplies a callee every arm flows into: 21 x 10" do
      expect(total(case_src(20, helper_arm: -1, after: "helper"), 10)).to eq(210)
    end

    it "gives the method's own count when every slot is worth 1" do
      src = case_src(20)
      expect(pc.count(body_of(src))).to eq(21)
      expect(total(src, 1)).to eq(21)
    end

    it "does not multiply a callee by paths that already returned" do
      src = "def m\n  return helper if a\n  b\nend"
      # 10 leaving through helper + 1 falling through to b
      expect(total(src, 10)).to eq(11)
    end

    it "folds call-free parts to numbers" do
      wire = pc.to_wire(pc.expr(body_of("def m(x)\n  if x == 1\n    1\n  else\n    2\n  end\nend")))
      expect(wire.flatten.count("call")).to eq(1) # `==`; `x` is a parameter, not a call
      expect(wire.flatten.count("k")).to be >= 1
    end
  end

  describe "collected graph" do
    let(:config) { Archbuddy::Collect::Config.new(language: "ruby") }

    def anonymize(root)
      Archbuddy::Collect::Anonymizer.new(
        Archbuddy::Collect::Registry.for("ruby").new(root, config).collect,
        tool: "archbuddy test", adapter: "ruby"
      ).call
    end

    def id_for(result, sym)
      result.id_map["ids"].find { |_i, d| d["symbol"] == sym }&.first
    end

    let(:source) do
      <<~RUBY
        class Router
          def route(k)
            case k
            when 1 then helper
            when 2 then 2
            else 3
            end
          end

          def helper
            1
          end
        end
      RUBY
    end

    it "puts the callee's id inside the arm that calls it" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "app"))
        File.write(File.join(dir, "app/router.rb"), source)
        result = anonymize(dir)

        route  = result.graph["nodes"].find { |n| n["id"] == id_for(result, "Router#route") }
        helper = id_for(result, "Router#helper")

        alt = route["flow"].find { |part| part.is_a?(Array) && part.first == "alt" } ||
              (route["flow"].first == "alt" ? route["flow"] : nil)
        expect(alt).not_to be_nil
        arms = alt.drop(1)
        expect(arms).to include(["call", helper])
        expect(arms.count { |a| a.flatten.include?(helper) }).to eq(1)
        expect(ArchitectureAuditor::Contract::Validator.valid?(:graph, result.graph)).to be(true)
      end
    end

    it "gives every parsed method a flow, even one with no calls" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "app"))
        File.write(File.join(dir, "app/router.rb"), source)
        result = anonymize(dir)

        helper = result.graph["nodes"].find { |n| n["id"] == id_for(result, "Router#helper") }
        expect(helper["flow"]).to eq(["k", 1, 0, 0])
      end
    end
  end
end
