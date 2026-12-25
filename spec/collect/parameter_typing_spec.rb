# frozen_string_literal: true

require "tmpdir"
require "fileutils"

# A method parameter has the type every caller proved for its argument, when
# every caller can be seen. A caller we cannot see, or one argument nothing
# proves, leaves the parameter unknown.
RSpec.describe "Parameters typed from what their callers pass" do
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

  let(:models) do
    <<~RUBY
      class Notice
        def deliver
          1
        end
      end

      class Alarm
        def deliver
          2
        end
      end
    RUBY
  end

  def mailer(body)
    { "app/models.rb" => models, "app/mailer.rb" => <<~RUBY }
      class Mailer
        def send_all
          #{body.gsub("\n", "\n    ")}
        end

        def ring(notice)
          notice.deliver
        end
      end
    RUBY
  end

  it "types a parameter from its one caller" do
    result = collect(mailer("ring(Notice.new)"))

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  it "types a parameter every caller agrees on" do
    result = collect(mailer("ring(Notice.new)\nn = Notice.new\nring(n)"))

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  it "leaves a parameter unknown when callers disagree" do
    result = collect(mailer("ring(Notice.new)\nring(Alarm.new)"))

    expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver", "Alarm#deliver")
  end

  it "leaves a parameter unknown when one caller's argument proves nothing" do
    result = collect(mailer("ring(Notice.new)\nring(@whatever)"))

    expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
  end

  it "ignores a literal nil from one caller" do
    result = collect(mailer("ring(Notice.new)\nring(nil)"))

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  it "leaves a parameter unknown when a splat hides which argument is which" do
    result = collect(mailer("ring(Notice.new)\nargs = [Alarm.new]\nring(*args)"))

    expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
  end

  it "follows a parameter passed on to another method's parameter" do
    files = mailer("relay(Notice.new)")
    files["app/mailer.rb"] = files["app/mailer.rb"].sub("  def ring(notice)", <<~RUBY.chomp.gsub(/^/, "  "))
      def relay(item)
        ring(item)
      end

      def ring(notice)
    RUBY
    result = collect(files)

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  it "binds keyword arguments by name" do
    files = mailer("ring(notice: Notice.new, other: Alarm.new)")
    files["app/mailer.rb"] = files["app/mailer.rb"].sub("def ring(notice)", "def ring(other: nil, notice:)")
    result = collect(files)

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  it "leaves a parameter unknown when an omitted default is a value it cannot type" do
    files = mailer("ring(Notice.new)\nring")
    files["app/mailer.rb"] = files["app/mailer.rb"].sub("def ring(notice)", "def ring(notice = default_notice)")
    result = collect(files)

    expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
  end

  it "keeps the type when an omitted default is nil" do
    files = mailer("ring(Notice.new)\nring")
    files["app/mailer.rb"] = files["app/mailer.rb"].sub("def ring(notice)", "def ring(notice = nil)")
    result = collect(files)

    expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
  end

  describe "callers we cannot see" do
    it "leaves a parameter unknown when the name is written as a symbol" do
      result = collect(mailer("ring(Notice.new)\nsend(:ring, Alarm.new)"))

      expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
    end

    it "still types a parameter whose name is only a hash key" do
      result = collect(mailer("ring(Notice.new)\noptions = { ring: 1 }"))

      expect(callees(result, "Mailer#ring")).to eq(["Notice#deliver"])
    end

    it "leaves a parameter unknown when some call of that name is unresolved" do
      result = collect(mailer("ring(Notice.new)\nsomething_unknown.ring(Alarm.new)"))

      expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
    end

    it "leaves a parameter unknown when a call of that name sits outside any method" do
      files = mailer("ring(Notice.new)")
      files["app/boot.rb"] = "Mailer.new.ring(Alarm.new)\n"
      result = collect(files)

      expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
    end

    it "leaves a parameter unknown when a view template names the method" do
      files = mailer("ring(Notice.new)")
      files["app/views/notices/show.html.erb"] = "<%= ring(@alarm) %>\n"
      result = collect(files)

      expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
    end

    it "leaves a parameter unknown when an override forwards to it with super" do
      files = mailer("ring(Notice.new)")
      files["app/loud_mailer.rb"] = <<~RUBY
        class LoudMailer < Mailer
          def ring(notice)
            super
          end
        end
      RUBY
      result = collect(files)

      expect(callees(result, "Mailer#ring")).not_to include("Notice#deliver")
    end
  end
end
