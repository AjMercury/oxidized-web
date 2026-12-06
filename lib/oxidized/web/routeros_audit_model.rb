# frozen_string_literal: true

require 'oxidized/model/routeros'
require 'oxidized/web/routeros_audit'
require 'timeout'

# Load this from the local RouterOS model to extend the existing backup session.
class RouterOS
  class AuditTimeout < Timeout::Error; end

  # Compact exports can omit the default GPS clock setting or emit it as a
  # section of its own. Preserve every non-default command in that section.
  DEFAULT_GPS_BLOCK = %r{^/system[ \t]+gps[ \t]*\r?\nset[ \t]+set-system-time=no[ \t]*(?:\r?\n|\z)(?=(?:[ \t]*(?:\#[^\r\n]*)?\r?\n)*(?:/|\z))}
  DEFAULT_GPS_TERSE = %r{^/system[ \t]+gps[ \t]+set[ \t]+set-system-time=no[ \t]*(?:\r?\n|\z)}

  cmd :all do |output, command|
    if command == '/export' || command.start_with?('/export ')
      output.gsub(DEFAULT_GPS_BLOCK, '').gsub(DEFAULT_GPS_TERSE, '')
    else
      output
    end
  end

  AUDIT_TIMEOUT = 10
  AUDIT_COMMAND = <<~'ROUTEROS'.lines.map(&:strip).join(' ').freeze
    :local auditBuffer "AUDIT_BUFFER_NAME";
    :if ($auditBuffer != "memory") do={
      :if ([:len [/system logging action find where name=$auditBuffer and target=memory]] = 0) do={
        :error "Audit buffer must be a memory logging action";
      };
    };
    :put ("OXIDIZED-AUDIT-BEGIN|" . [/system resource get uptime]);
    :foreach entry in=[/log print as-value where topics~"system" and topics~"info" and message~" by "] do={
      :local buf [:tostr ($entry->"buffer")];
      :if (($buf = $auditBuffer) || (($buf = "") && ($auditBuffer = "memory"))) do={
        :local msg ($entry->"message");
        :local newline [:find $msg "\n"];
        :if ([:typeof $newline] = "num") do={ :set msg [:pick $msg 0 $newline]; };
        :put ("OXIDIZED-AUDIT|" . ($entry->".id") . "|" . ($entry->"time") . "|" . $msg);
      };
    };
    :put "OXIDIZED-AUDIT-END";
  ROUTEROS

  post do
    collect_change_log
    ''
  rescue StandardError => e
    logger.warn "Unable to read or save RouterOS change log for #{node.name} (#{e.class})"
    ''
  end

  private

  def collect_change_log
    return if screenscrape

    timeout = AUDIT_TIMEOUT
    if Thread.current.is_a?(Oxidized::Job)
      # Core can wait for the SSH channel during disconnect even after this read times out.
      remaining = Oxidized.config.timelimit - (Time.now.utc - Thread.current.start)
      timeout = [timeout, remaining - node.timeout - 1].min
    end
    unless timeout.positive?
      logger.warn "Skipping RouterOS change log for #{node.name}: backup job has insufficient time remaining"
      return
    end

    buffer = (vars(:routeros_audit_buffer) || 'memory').to_s
    raise ArgumentError, 'Invalid RouterOS audit buffer' unless buffer.match?(/\A[a-zA-Z0-9]+\z/)

    Timeout.timeout(timeout, AuditTimeout) do
      output = cmd AUDIT_COMMAND.sub('AUDIT_BUFFER_NAME', buffer)
      next unless output

      identity = [node.group, node.name].compact.join('/')
      Oxidized::API::RouterOSAudit.new.record(identity, output)
    end
  end
end
