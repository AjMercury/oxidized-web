require_relative '../spec_helper'
require 'oxidized/web/routeros_audit_model'
require 'oxidized/output/git'

describe Oxidized::API::RouterOSAudit do
  include Rack::Test::Methods

  def app
    AuthenticatedWebTestGateway
  end

  before do
    @directory = Dir.mktmpdir('routeros-audit')
    @path = File.join(@directory, 'audit.sqlite3')
    @audit = Oxidized::API::RouterOSAudit.new(@path)
    @device = 'branch/east/router1'
  end

  after do
    FileUtils.remove_entry(@directory)
  end

  def snapshot(uptime, *rows)
    ["OXIDIZED-AUDIT-BEGIN|#{uptime}", *rows, 'OXIDIZED-AUDIT-END'].join("\r\n")
  end

  it 'retains all actors in an overlapping poll without collapsing separate same-second changes' do
    first = 'OXIDIZED-AUDIT|*10|13:05:11|device changed by netops'
    second = 'OXIDIZED-AUDIT|*11|13:05:11|device changed by netops'
    third = 'OXIDIZED-AUDIT|*12|2026-10-24 13:06:01|new script scheduled by winbox-3.41/tcp-msg(winbox):alex@example.net@192.0.2.1 (*2 = /system scheduler add on-event="by decoy")'
    fourth = 'OXIDIZED-AUDIT|*13|13:07:08|script removed from scheduler by tcp-msg(winbox):proxy@192.0.2.1/msg-proxy-7.26/romon-msg:sam@BC:24:11:6A:AE:C3'
    fifth = 'OXIDIZED-AUDIT|*14|13:07:52|device changed by scheduler:backup by ops/action:8 (/interface set guest-wifi disabled=yes)'
    @audit.record(@device, snapshot('00:10:00', first, second), collected_at: 600)

    reopened = Oxidized::API::RouterOSAudit.new(@path)
    reopened.record(@device, snapshot('02:10:00', first.sub('|13:05:11', '|oct/24 13:05:11'), second, third, fourth, fifth), collected_at: 7800)
    events = reopened.history(@device)[:events]

    _(events.map { |event| event.values_at('actor', 'action') }).must_equal [
      ['scheduler:backup by ops/action:8', 'device changed'], ['sam', 'script removed from scheduler'],
      ['alex@example.net', 'new script scheduled'], ['netops', 'device changed'], ['netops', 'device changed']
    ]
    _(File.binread(@path)).wont_include('on-event')
  end

  it 'accepts a reused log ID after reboot and keeps the previous change' do
    first = 'OXIDIZED-AUDIT|*10|13:05:11|device changed by netops'
    @audit.record(@device, snapshot('00:10:00', first), collected_at: 600)
    @audit.record(@device, snapshot('00:03:00', first), collected_at: 1800)

    _(@audit.history(@device)[:events].map { |event| event.fetch('collected_at') }).must_equal [1800, 600]
  end

  it 'keeps one copy of overlapping entries when the server clock moves forward' do
    first = 'OXIDIZED-AUDIT|*1|13:05:11|device changed by netops'
    @audit.record(@device, snapshot('10m', first), collected_at: 600)
    @audit.record(@device, snapshot('11m', first), collected_at: 4200)

    _(@audit.history(@device)[:events].length).must_equal 1
  end

  def routeros_backup_model(export, timelimit: 3, node_timeout: 2)
    config = stub('Core config', input: stub(utf8_encoded?: true), timelimit: timelimit)
    Oxidized.stubs(:config).returns(config)
    model = RouterOS.new
    model.stubs(:vars).returns(nil)
    model.node = stub(group: 'branch/east', name: 'router1', timeout: node_timeout)
    model.input = mock('RouterOS SSH connection')
    model.input.expects(:cmd).with('/system resource print').returns("version: 7.19\n")
    model.input.expects(:cmd).with('/system package update print').returns("installed-version: 7.19\n")
    model.input.stubs(:cmd).with('/system history print without-paging').returns('')
    model.input.expects(:cmd).with('/export show-sensitive').returns(export)
    model
  end

  it 'runs inside the RouterOS backup model without putting audit records in the configuration' do
    Oxidized::API::RouterOSAudit.expects(:new).returns(@audit)
    export = "/ip dns\nset allow-remote-requests=no\n"
    model = routeros_backup_model(export)
    model.stubs(:vars).with(:routeros_audit_buffer).returns('auditlog')
    event = 'OXIDIZED-AUDIT|*1|13:05:11|DNS settings changed by ssh:reza@192.0.2.4'
    model.input.expects(:cmd).with(regexp_matches(%r{:local auditBuffer "auditlog".*target=memory.*?/log print as-value})).returns(snapshot('1h', event))

    configuration = model.get.to_cfg
    _(configuration).must_include(export)
    _(configuration).wont_include('reza')
    _(@audit.history(@device)[:events].first['actor']).must_equal 'reza'
  end

  it 'does not save Git revisions for the optional default GPS block but saves real GPS changes' do
    Oxidized::API::RouterOSAudit.stubs(:new).returns(@audit)
    service = "/ip service\nset ssh disabled=no\n"
    exports = [
      service,
      "/system gps\r\nset set-system-time=no\r\n#{service}",
      "/system gps set set-system-time=no\n#{service}",
      "/system gps\nset set-system-time=yes\n#{service}",
      "/system gps\nset set-system-time=no\nset enabled=yes port=usb1\n#{service}"
    ]
    configs = exports.map do |export|
      model = routeros_backup_model(export)
      model.input.stubs(:cmd).with(regexp_matches(%r{/log print as-value})).returns(snapshot('1h'))
      model.get
    end

    repo = File.join(@directory, 'configs.git')
    git_config = stub(repo: repo, user: 'Test backup', email: 'test@example.invalid')
    Oxidized.stubs(:config).returns(stub(output: stub(git: git_config)))
    git = Oxidized::Output::Git.new

    _(configs.map { |config| git.store('router1', config, msg: 'Backup') }).must_equal [true, false, false, true, true]
    _(configs[3].to_cfg).must_include("/system gps\nset set-system-time=yes\n")
    _(configs.last.to_cfg).must_include("/system gps\nset set-system-time=no\nset enabled=yes port=usb1\n")
  end

  it 'returns the collected configuration when the optional audit read times out' do
    Oxidized::API::RouterOSAudit.expects(:new).never
    export = "/ip dns\nset allow-remote-requests=no\n"
    model = routeros_backup_model(export, node_timeout: 1)
    audit_attempted = false
    model.input.stubs(:cmd).with do |command|
      next false unless command.include?('/log print as-value')

      audit_attempted = true
      sleep 4
      true
    end.returns('')
    model.node.define_singleton_method(:run) { [:success, model.get] }

    job = Oxidized::Job.new(model.node)
    job.join

    assert audit_attempted
    _(job.status).must_equal :success
    _(job.config.to_cfg).must_include(export)
  end

  it 'skips audit collection when a backup job has no time to spare' do
    export = "/ip dns\nset allow-remote-requests=no\n"
    model = routeros_backup_model(export, node_timeout: 3)
    model.input.expects(:cmd).with(regexp_matches(%r{/log print as-value})).never
    model.node.define_singleton_method(:run) { [:success, model.get] }

    job = Oxidized::Job.new(model.node)
    job.join

    _(job.status).must_equal :success
    _(job.config.to_cfg).must_include(export)
  end

  it 'shows change events safely in grouped history even when there are no Git versions' do
    event = 'OXIDIZED-AUDIT|*1|13:05:11|interface <uplink> changed by <operator>'
    @audit.record(@device, snapshot('3m2s', event), collected_at: 600)
    Oxidized::API::RouterOSAudit.expects(:new).returns(@audit)
    app.set(:nodes, mock(version: []))
    app.prepare(:viewer)

    get '/node/version', node_full: @device

    _(last_response).must_be :ok?
    _(last_response.body).must_include('<td>&lt;operator&gt;</td>')
    _(last_response.body).must_include('<td>interface &lt;uplink&gt; changed</td>')
  end

  it 'keeps the grouped device and shows the remaining events when following Older events' do
    rows = (1..51).map { |id| "OXIDIZED-AUDIT|*#{id.to_s(16)}|13:05:11|device changed by operator-#{id}" }
    @audit.record(@device, snapshot('1h', *rows), collected_at: 600)
    Oxidized::API::RouterOSAudit.expects(:new).twice.returns(@audit)
    nodes = mock('grouped inventory')
    nodes.expects(:version).with('router1', 'branch/east').twice.returns([])
    app.set(:nodes, nodes)
    app.prepare(:viewer)

    get '/node/version', node_full: @device

    _(last_response.body).must_include('<td>operator-51</td>')
    _(last_response.body).wont_include('<td>operator-1</td>')
    older_url = last_response.body[/href="([^"]+)"[^>]*>Older events</, 1]
    refute_nil older_url

    get CGI.unescapeHTML(older_url).partition('#').first

    _(last_response).must_be :ok?
    _(last_response.body).must_include('<td>operator-1</td>')
    _(last_response.body).wont_include('<td>operator-2</td>')
  end
end
