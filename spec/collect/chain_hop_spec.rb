# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# A call whose receiver is itself a call (`job.message.deliver`) is typed one
# step at a time from proven facts: the inner receiver's type, the method the
# step runs on it, and what that method provably returns. `x.class` is x's
# class object. The first step that cannot be proven stops the walk.
RSpec.describe "Chained receivers typed step by step" do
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

        def itself_again
          self
        end
      end
    RUBY
  end

  it "follows a method whose return is a constructor" do
    result = collect(
      "app/notice.rb" => notice,
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            notice.deliver
          end

          def notice
            @notice ||= Notice.new
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).to eq(["Job#notice", "Notice#deliver"])
  end

  it "follows several steps, including a method that returns self" do
    result = collect(
      "app/notice.rb" => notice,
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            notice.itself_again.deliver
          end

          def notice
            Notice.new
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).to include("Notice#itself_again", "Notice#deliver")
  end

  it "stops at a step whose return cannot be proven" do
    result = collect(
      "app/notice.rb" => notice,
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            notice.deliver
          end

          def notice
            @urgent ? Alarm.new : Notice.new
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).not_to include("Notice#deliver")
  end

  it "treats an early `return nil` as no other type" do
    result = collect(
      "app/notice.rb" => notice,
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            pick.deliver
          end

          def pick
            return nil if @off

            Notice.new
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).to include("Notice#deliver")
  end

  it "stops at an early return of some other value" do
    result = collect(
      "app/notice.rb" => notice,
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            pick.deliver
          end

          def pick
            return Alarm.new if @urgent

            Notice.new
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).not_to include("Notice#deliver")
  end

  it "reads `x.class` as x's class, including a class method a superclass defines" do
    result = collect(
      "app/report.rb" => <<~RUBY,
        class Report
          def self.columns
            1
          end
        end
      RUBY
      "app/sales.rb" => <<~RUBY,
        class Sales < Report
        end
      RUBY
      "app/job.rb" => <<~RUBY
        class Job
          def perform
            Sales.new.class.columns
          end
        end
      RUBY
    )

    expect(callees(result, "Job#perform")).to include("Report.columns")
  end

  it "binds `self.class.setting` per subclass, like any other call on self" do
    result = collect(
      "app/base.rb" => <<~RUBY,
        class Base
          def render
            self.class.template
          end

          def self.template
            1
          end
        end
      RUBY
      "app/a.rb" => <<~RUBY
        class A < Base
          def self.template
            2
          end
        end
      RUBY
    )

    expect(callees(result, "Base#render")).to eq(["Base#render [self: A]", "Base#render [self: Base]"])
    expect(callees(result, "Base#render [self: A]")).to include("A.template")
    expect(callees(result, "Base#render [self: A]")).not_to include("Base.template")
  end
end
