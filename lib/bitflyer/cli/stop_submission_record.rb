# frozen_string_literal: true

require 'json'

module Bitflyer
  module Cli
    module StopSubmissionRecord
      UNVERIFIED = 'unverified'
      COMPLETED_PREFIX = 'completed:'

      def self.read_file(path)
        File.read(path, mode: File::RDONLY | File::NOFOLLOW)
      rescue Errno::ENOENT
        nil
      end

      def self.parse(value)
        status, parameters = read(value)
        completed = status.start_with?(COMPLETED_PREFIX)
        [status.delete_prefix(COMPLETED_PREFIX), parameters, completed]
      end

      def self.read(value)
        return [value.strip.empty? ? UNVERIFIED : value, nil] unless value.start_with?('{')

        data = JSON.parse(value)
        status = data['status']
        return [UNVERIFIED, nil] unless status.is_a?(String) && !status.strip.empty?

        parameters = data['parameters']
        [status, (parameters if valid_parameters?(parameters))]
      rescue JSON::ParserError
        [UNVERIFIED, nil]
      end

      def self.valid_parameters?(parameters)
        parameters.is_a?(Array) && parameters.size == 2 &&
          parameters.all? { |value| value.is_a?(Numeric) && value.finite? && value.positive? }
      end

      private_class_method :read, :valid_parameters?
    end
  end
end
