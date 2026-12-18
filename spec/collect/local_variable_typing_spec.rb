# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# A local variable has the type its assignment proved — any value a typing
# rule can prove, not only `Const.new` — while every assignment to it so far
# agrees. A block's own variables are separate from the method's.
RSpec.describe "Local variables typed from what they were assigned" do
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

  let(:notice) do
    <<~RUBY
      class Notice
        def deliver
          1
        end

        def self.build
          new
        end
      end
    RUBY
  end

  def job(body)
    <<~RUBY
      class Job
        def perform(flag, items)
          #{body.gsub("\n", "\n    ")}
        end

        def make_notice
          Notice.new
        end

        def make_alarm
          Alarm.new
        end
      end
    RUBY
  end

  def perform_callees(body)
    callees(collect("app/notice.rb" => notice, "app/job.rb" => job(body)), "Job#perform")
  end

  it "types a local from a method call it was assigned" do
    expect(perform_callees("n = make_notice\nn.deliver")).to include("Notice#deliver")
  end

  it "types a local holding a class" do
    expect(perform_callees("k = Notice\nk.build")).to include("Notice.build")
  end

  it "gives up when two assignments prove different types" do
    expect(perform_callees("n = flag ? 1 : 2\nif flag\n  n = make_notice\nelse\n  n = make_alarm\nend\nn.deliver"))
      .not_to include("Notice#deliver")
  end

  it "gives up when one assignment proves nothing" do
    expect(perform_callees("n = make_notice\nn = items.first if flag\nn.deliver")).not_to include("Notice#deliver")
  end

  it "stays unknown after a later agreeing assignment" do
    expect(perform_callees("n = make_notice\nn = make_alarm if flag\nn = make_notice\nn.deliver"))
      .not_to include("Notice#deliver")
  end

  it "treats `||=` as a value it cannot read" do
    expect(perform_callees("n = make_notice\nn ||= items.first\nn.deliver")).not_to include("Notice#deliver")
  end

  it "lets a block parameter hide the method's variable of the same name" do
    expect(perform_callees("n = make_notice\nitems.each { |n| n.deliver }")).not_to include("Notice#deliver")
  end

  it "restores the method's variable after the block" do
    expect(perform_callees("n = make_notice\nitems.each { |n| n }\nn.deliver")).to include("Notice#deliver")
  end

  it "sees the method's variable inside a block that does not redeclare it" do
    expect(perform_callees("n = make_notice\nitems.each { |i| n.deliver }")).to include("Notice#deliver")
  end
end
