# frozen_string_literal: true

module Archbuddy
  module Reflect
    # The association facts a boot manifest records (association_probe.rb):
    # for a model and an association name, whether it holds one record or a
    # collection, and which class those records are.
    #
    # Read defensively, like every manifest section: a manifest from an older
    # probe has no section and yields an empty table, and a malformed row is
    # skipped rather than trusted.
    class Associations
      Association = Struct.new(:macro, :target, :collection, :polymorphic, keyword_init: true)

      def self.from_manifest(manifest)
        section = (manifest || {})["associations"]
        return new({}) unless section.is_a?(Hash)

        rows = section.each_with_object({}) do |(cls, assocs), acc|
          next unless cls.is_a?(String) && assocs.is_a?(Hash)

          assocs.each do |name, f|
            next unless name.is_a?(String) && f.is_a?(Hash)

            acc[[cls, name]] = Association.new(
              macro: f["macro"].to_s, target: f["target"].is_a?(String) ? f["target"] : nil,
              collection: f["collection"] == true, polymorphic: f["polymorphic"] == true
            )
          end
        end
        new(rows)
      end

      def initialize(rows)
        @rows = rows
      end

      # @return [Association, nil]
      def fetch(cls, name)
        @rows[[cls, name]]
      end

      def size = @rows.size
      def empty? = @rows.empty?
    end
  end
end
