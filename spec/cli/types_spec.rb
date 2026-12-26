# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "yaml"
require "archbuddy/cli"

# `archbuddy types set` stamps a record with the digest the collector will
# compare, so a record an agent writes is used on the next collect; `list`
# says whether each record is in use or stale.
RSpec.describe Archbuddy::CLI::Types do
  let(:source) do
    <<~RUBY
      module Billing
        class Mailer
          def ring(notice)
            notice.deliver
          end

          def self.build(kind)
            kind.new
          end
        end
      end
    RUBY
  end

  def in_project
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app"))
      File.write(File.join(dir, "app/mailer.rb"), source)
      yield dir
    end
  end

  def collector_digest(src, name)
    node = Prism.parse(src).value.breadth_first_search { |n| n.is_a?(Prism::DefNode) && n.name == name }
    Archbuddy::Collect::TypeRecords.digest(node.slice)
  end

  it "records a parameter type stamped with the method's own digest" do
    in_project do |dir|
      expect do
        described_class::Set.new.call(path: dir, method: "Billing::Mailer#ring", param: "notice",
                                      type: "Notice", file: "app/mailer.rb", note: "only caller passes one")
      end.to output(/recorded parameter `notice` of Billing::Mailer#ring = Notice/).to_stdout

      row = YAML.safe_load(File.read(File.join(dir, ".archbuddy/types.yml")))["types"].first
      expect(row).to include("method" => "Billing::Mailer#ring", "param" => "notice", "type" => "Notice",
                             "note" => "only caller passes one")
      expect(row["digest"]).to eq(collector_digest(source, :ring))
    end
  end

  it "finds a singleton method by its collector name" do
    in_project do |dir|
      described_class::Set.new.call(path: dir, method: "Billing::Mailer.build", returns: true,
                                    type: "Notice", file: "app/mailer.rb")
      row = YAML.safe_load(File.read(File.join(dir, ".archbuddy/types.yml")))["types"].first
      expect(row["digest"]).to eq(collector_digest(source, :build))
    end
  end

  it "replaces the record for the same slot instead of adding a second" do
    in_project do |dir|
      2.times do |i|
        described_class::Set.new.call(path: dir, method: "Billing::Mailer#ring", param: "notice",
                                      type: "Type#{i}", file: "app/mailer.rb")
      end
      rows = YAML.safe_load(File.read(File.join(dir, ".archbuddy/types.yml")))["types"]
      expect(rows.map { |r| r["type"] }).to eq(["Type1"])
    end
  end

  it "lists a record as stale once its method changes" do
    in_project do |dir|
      described_class::Set.new.call(path: dir, method: "Billing::Mailer#ring", param: "notice",
                                    type: "Notice", file: "app/mailer.rb")
      expect { described_class::List.new.call(path: dir) }.to output(/in use \(asserted\)/).to_stdout

      File.write(File.join(dir, "app/mailer.rb"), source.sub("notice.deliver", "notice.deliver!"))
      expect { described_class::List.new.call(path: dir) }.to output(/stale/).to_stdout
    end
  end
end
