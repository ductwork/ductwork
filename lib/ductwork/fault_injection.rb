# frozen_string_literal: true

module Ductwork
  module FaultInjection
    class << self
      def failpoint(key)
        armed = @armed

        return if armed.nil?
        return if armed[0] != key.to_sym

        action = armed[1]

        warn "FAULT FIRING: #{key} -> #{action} (pid=#{::Process.pid})"

        case action
        when :kill then ::Process.kill(:KILL, ::Process.pid)
        when :raise then raise "FaultInjection: #{key}"
        when :sleep then sleep(1)
        when :exit then exit!(1)
        end
      end

      def with(key, action)
        previous = @armed
        @armed = [key.to_sym, action.to_sym].freeze

        yield
      ensure
        @armed = previous
      end
    end
  end
end
