# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# `::Billing::Check.call` names the same class as `Billing::Check.call`. The
# leading `::` only says "start the lookup at the top level", so the call must
# reach the app's own method instead of being read as an outside gem — a missed
# edge leaves the caller's cost without the callee's subtree.
RSpec.describe "Top-level constant receivers (`::Const`)" do
  let(:config) { Archbuddy::Collect::Config.new(language: "ruby") }

  def collect(dir)
    Archbuddy::Collect::Anonymizer.new(
      Archbuddy::Collect::Registry.for("ruby").new(dir, config).collect,
      tool: "archbuddy test", adapter: "ruby"
    ).call
  end

  def id_for(result, sym)
    result.id_map["ids"].find { |_i, d| d["symbol"] == sym }&.first
  end

  def callees(result, sym)
    from = id_for(result, sym)
    result.graph["edges"].select { |e| e["from"] == from }.map { |e| e["to"] }
  end

  it "resolves `::Const.method` and `::Const.new.method` to the app's own methods" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app"))
      File.write(File.join(dir, "app/check.rb"), <<~RUBY)
        module Billing
          class Check
            def call
              1
            end

            def run
              2
            end
          end
        end
      RUBY
      File.write(File.join(dir, "app/job.rb"), <<~RUBY)
        class Job
          def perform
            ::Billing::Check.call
          end

          def preview
            ::Billing::Check.new.run
          end
        end
      RUBY
      result = collect(dir)

      expect(callees(result, "Job#perform")).to include(id_for(result, "Billing::Check#call"))
      expect(callees(result, "Job#preview")).to include(id_for(result, "Billing::Check#run"))
    end
  end
end
