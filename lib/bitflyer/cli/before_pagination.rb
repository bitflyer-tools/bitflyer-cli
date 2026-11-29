# frozen_string_literal: true

module Bitflyer
  module Cli
    module BeforePagination
      class InvalidPage < StandardError; end

      def self.next_cursor(rows, before:, page_size:)
        final_page = rows.size < page_size
        return if before.nil? && final_page

        ids = rows.map { |row| row['id'] }
        raise InvalidPage unless ids.all? { |id| valid_id?(id, before) }

        ids.min unless final_page
      end

      def self.valid_id?(id, before)
        id.is_a?(Integer) && id.positive? && (before.nil? || id < before)
      end

      private_class_method :valid_id?
    end
  end
end
