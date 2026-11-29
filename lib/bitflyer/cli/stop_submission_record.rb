# frozen_string_literal: true

require 'digest'
require 'json'
require 'bitflyer/cli/durable_file'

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

      def self.read_completion(path, parameters)
        record_path = completion_path(path, parameters)
        value = read_file(record_path)
        return unless value

        acceptance_id, saved_parameters, completed = parse(value)
        return yield(record_path) if !completed || acceptance_id.empty? || saved_parameters != parameters

        [acceptance_id, 'COMPLETED', record_path, saved_parameters]
      end

      def self.write(path, status, parameters)
        DurableFile.replace(path, JSON.generate(status: status, parameters: parameters))
      end

      def self.archive(path, status, parameters)
        write(completion_path(path, parameters), status, parameters)
      end

      def self.completion_path(path, parameters)
        digest = Digest::SHA256.hexdigest(parameters.map { |value| value.to_r.to_s }.to_json)
        "#{path}.completed-#{digest}"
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

      private_class_method :completion_path, :read, :valid_parameters?
    end
  end
end
