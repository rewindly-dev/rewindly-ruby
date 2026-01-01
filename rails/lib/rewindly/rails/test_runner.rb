# frozen_string_literal: true

module Rewindly
  module Rails
    # Runs the same framework command in two fresh, sequential processes.
    # Framework adapters select tests using REWINDLY_TEST_MODE.
    class TestRunner
      USAGE = <<~TEXT.freeze
        Usage: rewindly-test [--] COMMAND [ARGS...]

        Run untagged tests directly, then rewindly-tagged tests through the proxy.
        Examples:
          bundle exec rewindly-test bin/rails test
          bundle exec rewindly-test bundle exec rspec
      TEXT

      def initialize(output: $stderr)
        @output = output
      end

      def run(arguments)
        command = arguments.dup
        command.shift if command.first == "--"
        if command.empty? || %w[-h --help].include?(command.first)
          @output.print(USAGE)
          return command.empty? ? 64 : 0
        end

        result = 0
        %w[direct proxy].each do |mode|
          @output.puts("[Rewindly] Running #{mode} tests")
          @output.flush
          # The array form forces an executable invocation even for a command
          # containing spaces or shell metacharacters. Arguments stay intact.
          system({ "REWINDLY_TEST_MODE" => mode }, [command.first, command.first], *command.drop(1))
          status = $?
          code = status.exitstatus || (128 + status.termsig)
          result = code if result.zero? && !code.zero?
          break if status.signaled? || [130, 143].include?(code)
        end
        result
      rescue Errno::ENOENT => error
        @output.puts(error.message)
        127
      end
    end
  end
end
