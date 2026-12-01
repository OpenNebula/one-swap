# Unit tests for NetAppShift::Helper (netapp_shift_helper.rb).
#
# Run with: ruby tests/netapp_shift_helper_test.rb
#
# netapp_shift_helper.rb has no OpenNebula dependencies, so unlike the
# oneswap_helper tests no require shims are needed. The appliance is faked at
# the single transport chokepoint (#api_request), which exercises every
# endpoint path, payload and response-handling decision above it.

require 'minitest/autorun'
require 'json'
require 'logger'
require 'tmpdir'

require_relative '../netapp_shift_helper'

QUIET = Logger.new(File::NULL)

# Records every request and replays canned responses. Routes are keyed by
# path (String for exact match, Regexp otherwise); a callable route is invoked
# per request so a sequence of differing responses can be replayed.
class FakeAppliance

    SESSION = {
        '/api/tenant/session'     => { 'session' => { '_id' => 'sid-1' } },
        '/api/tenant/session/end' => {}
    }.freeze

    attr_reader :calls

    def initialize(routes = {})
        @routes = SESSION.merge(routes)
        @calls  = []
    end

    def handle(method_class, port, path, body: nil, session: nil, timeout: nil, raw: false)
        @calls << { :verb => method_class::METHOD, :port => port, :path => path,
                    :body => body, :session => session, :timeout => timeout }

        key = @routes.keys.find {|k| k.is_a?(Regexp) ? path.match?(k) : k == path }

        raise "test: unrouted #{method_class::METHOD} #{path}" if key.nil?

        route = @routes[key]
        return route unless route.respond_to?(:call)

        # Routes taking one argument also get the verb, for paths that list and create.
        route.arity == 1 ? route.call(method_class::METHOD) : route.call
    end

    def paths(verb = nil)
        @calls.select {|c| verb.nil? || c[:verb] == verb }.map {|c| c[:path] }
    end

    def find(path_fragment)
        @calls.find {|c| c[:path].include?(path_fragment) }
    end

end

# Replays the given responses in order, repeating the last one forever.
def sequence(*responses)
    queue = responses.dup
    -> { queue.length > 1 ? queue.shift : queue.first }
end

def helper_with(routes = {}, options = {})
    helper = NetAppShift::Helper.new({ :server   => 'https://shift.local',
                                       :username => 'admin',
                                       :password => 's3cr3t',
                                       :logger   => QUIET }.merge(options))
    fake = FakeAppliance.new(routes)

    helper.define_singleton_method(:api_request) do |mc, port, path, **kw|
        fake.handle(mc, port, path, **kw)
    end
    # never actually wait in tests
    helper.define_singleton_method(:sleep) {|*| nil }

    [helper, fake]
end

BLUEPRINTS = {
    'list' => [
        { '_id' => 'bp-1', 'name' => 'multidisk', 'protectionGroups' => [{ '_id' => 'rg-1' }] },
        { '_id' => 'bp-2', 'name' => 'waves',
          'protectionGroups' => [{ '_id' => 'rg-1' }, { '_id' => 'rg-2' }] }
    ]
}.freeze

GROUPS = {
    'list' => [
        { '_id' => 'rg-1', 'name' => 'group1',
          'vms' => [{ '_id' => 'vm-1', 'name' => 'web01' },
                    { '_id' => 'vm-2', 'name' => 'web02' }] },
        { '_id' => 'rg-2', 'name' => 'group2', 'vms' => [{ '_id' => 'vm-3', 'name' => 'db01' }] },
        { '_id' => 'rg-9', 'name' => 'unrelated', 'vms' => [{ '_id' => 'vm-9', 'name' => 'other' }] }
    ]
}.freeze

SETUP_ROUTES = {
    '/api/setup/drplan'          => BLUEPRINTS,
    '/api/setup/protectionGroup' => GROUPS
}.freeze

def steps(*statuses)
    { 'steps' => statuses.each_with_index.map do |s, i|
        { 'description' => "step #{i}", 'status' => s }
    end }
end

class DeleteBlueprintTest < Minitest::Test

    def test_clears_executions_then_deletes_blueprint_and_groups
        deleted = '/api/recovery/execution/deleteExecution?drPlanId=bp-2&excludeFlag=false'
        helper, fake = helper_with(SETUP_ROUTES.merge(deleted                           => {},
                                                      '/api/setup/drplan/bp-2'          => {},
                                                      '/api/setup/protectionGroup/rg-1' => {},
                                                      '/api/setup/protectionGroup/rg-2' => {}),
                                   :notify => ->(_m) {})

        helper.delete_blueprint('waves')

        assert_equal [deleted, '/api/setup/drplan/bp-2',
                      '/api/setup/protectionGroup/rg-1', '/api/setup/protectionGroup/rg-2'],
                     fake.paths('DELETE')
        assert_equal NetAppShift::Helper::RECOVERY_PORT, fake.find('deleteExecution')[:port]
    end

end

# What scripts/shift_reset.rb uses.
class ResetTest < Minitest::Test

    def test_log_bundle_waits_then_downloads_from_where_shift_says
        key = 'oneswap-x_last6h_2026'
        helper, fake = helper_with(
            '/api/monitoring/logs/zip'                  => { 'status' => 'submitted', 'key' => key,
                                                             'downloadUrl' => "/api/monitoring/logs/zip/#{key}/download" },
            "/api/monitoring/logs/zip/#{key}/status"   => sequence({ 'status' => 'processing' },
                                                                   { 'status' => 'completed' }),
            "/api/monitoring/logs/zip/#{key}/download" => 'PK zip bytes'
        )

        assert_equal ["#{key}.zip", 'PK zip bytes'], helper.log_bundle(6)
        assert_equal 6, fake.find('/api/monitoring/logs/zip')[:body]['lastHours']
        assert_equal NetAppShift::Helper::MONITORING_PORT, fake.find('/download')[:port]
        assert_equal 2, fake.paths.count("/api/monitoring/logs/zip/#{key}/status")
    end

    def test_inventory_lists_everything
        helper, = helper_with(SETUP_ROUTES.merge('/api/setup/site'         => { 'list' => [{ '_id' => 's1' }] },
                                                 '/api/recovery/execution' => { 'list' => [{ '_id' => 'e1' }] }))

        found = helper.inventory

        assert_equal %w[bp-1 bp-2], found[:blueprints].map {|b| b['_id'] }
        assert_equal %w[rg-1 rg-2 rg-9], found[:resource_groups].map {|r| r['_id'] }
        assert_equal ['s1'], found[:sites].map {|s| s['_id'] }
        assert_equal ['e1'], found[:executions].map {|e| e['_id'] }
    end

    def test_deletes_a_site_and_a_resource_group
        helper, fake = helper_with('/api/setup/site/s1' => {}, '/api/setup/protectionGroup/rg-2' => {})

        helper.delete_resource_group('rg-2')
        helper.delete_site('s1')

        assert_equal ['/api/setup/protectionGroup/rg-2', '/api/setup/site/s1'], fake.paths('DELETE')
    end

end

class ConstructorTest < Minitest::Test

    def test_bare_host_gets_https
        helper, = helper_with({}, :server => '10.0.0.5')
        assert_equal 'https://10.0.0.5', helper.server
    end

    def test_trailing_slash_stripped
        helper, = helper_with({}, :server => 'https://shift.local/')
        assert_equal 'https://shift.local', helper.server
    end

    def test_port_rejected
        err = assert_raises(ArgumentError) { helper_with({}, :server => 'https://10.0.0.5:3700') }
        assert_includes err.message, 'must not include a port'
    end

    def test_missing_credentials_rejected
        assert_raises(ArgumentError) { helper_with({}, :username => '') }
        assert_raises(ArgumentError) { helper_with({}, :password => '') }
    end

end

class BlueprintVmNamesTest < Minitest::Test

    def test_single_group
        helper, = helper_with(SETUP_ROUTES)
        assert_equal %w[web01 web02], helper.blueprint_vm_names('multidisk')
    end

    def test_multiple_groups_in_order
        helper, = helper_with(SETUP_ROUTES)
        assert_equal %w[web01 web02 db01], helper.blueprint_vm_names('waves')
    end

    def test_unknown_blueprint_lists_available
        helper, = helper_with(SETUP_ROUTES)

        err = assert_raises(NetAppShift::OperationError) { helper.blueprint_vm_names('nope') }

        assert_includes err.message, 'multidisk'
        assert_includes err.message, 'waves'
    end

    # One login for the whole run, ended by close (at exit).
    def test_session_kept_across_calls_and_ended_by_close
        helper, fake = helper_with(SETUP_ROUTES)
        helper.blueprint_vm_names('multidisk')
        helper.blueprint_vm_names('waves')

        assert_equal 1, fake.paths.count('/api/tenant/session')
        refute_includes fake.paths, '/api/tenant/session/end'

        helper.close
        assert_equal 1, fake.paths.count('/api/tenant/session/end')
        assert_equal 'sid-1', fake.find('/api/tenant/session/end')[:session]
    end

    def test_session_kept_after_a_failure
        helper, fake = helper_with(SETUP_ROUTES)
        assert_raises(NetAppShift::OperationError) { helper.blueprint_vm_names('nope') }
        helper.blueprint_vm_names('multidisk')

        assert_equal 1, fake.paths.count('/api/tenant/session')
    end

    # Shift answers 401 for a session that has expired or been ended.
    def test_expired_session_logs_in_again_and_retries
        logins    = sequence({ 'session' => { '_id' => 'sid-1' } }, { 'session' => { '_id' => 'sid-2' } })
        expired   = NetAppShift::OperationError.new('ETSCVSES002: Active session not found', :http_status => 401)
        blueprint = [-> { raise expired }, -> { BLUEPRINTS }]
        helper, fake = helper_with(SETUP_ROUTES.merge('/api/tenant/session' => logins,
                                                      '/api/setup/drplan'   => -> { blueprint.shift.call }))

        assert_equal %w[web01 web02], helper.blueprint_vm_names('multidisk')
        assert_equal 2, fake.paths.count('/api/tenant/session')
        assert_equal %w[sid-1 sid-2], fake.calls.select {|c| c[:path] == '/api/setup/drplan' }.map {|c| c[:session] }
    end

    def test_other_errors_are_not_retried
        failing = -> { raise NetAppShift::OperationError.new('boom', :http_status => 500) }
        helper, fake = helper_with(SETUP_ROUTES.merge('/api/setup/drplan' => failing))

        assert_raises(NetAppShift::OperationError) { helper.blueprint_vm_names('multidisk') }
        assert_equal 1, fake.paths.count('/api/tenant/session')
    end

    def test_blueprint_vms_carry_their_resource_group
        helper, = helper_with(SETUP_ROUTES)

        assert_equal [{ :name => 'web01', :id => 'vm-1', :resource_group => 'group1' },
                      { :name => 'web02', :id => 'vm-2', :resource_group => 'group1' },
                      { :name => 'db01',  :id => 'vm-3', :resource_group => 'group2' }],
                     helper.blueprint_vms('waves')
    end

    def test_blueprint_summaries_join_groups_and_vms
        helper, = helper_with(SETUP_ROUTES)
        summaries = helper.blueprint_summaries

        assert_equal %w[multidisk waves], summaries.map {|bp| bp[:name] }

        waves = summaries.find {|bp| bp[:name] == 'waves' }
        assert_equal %w[group1 group2], waves[:resource_groups]
        assert_equal %w[web01 web02 db01], waves[:vms]

        # the unrelated group is not attached to any blueprint
        refute_includes summaries.flat_map {|bp| bp[:vms] }, 'other'
    end

    def test_blueprint_summaries_survive_a_dangling_group_reference
        blueprints = { 'list' => [{ '_id' => 'bp-x', 'name' => 'stale',
                                    'protectionGroups' => [{ '_id' => 'gone' }] }] }
        helper, = helper_with(SETUP_ROUTES.merge('/api/setup/drplan' => blueprints))

        assert_equal [{ :name => 'stale', :id => 'bp-x',
                        :resource_groups => [], :vms => [] }],
                     helper.blueprint_summaries
    end

    def test_session_is_reused_not_reopened
        helper, fake = helper_with(SETUP_ROUTES)
        helper.blueprint_vm_names('multidisk')

        # one open for the whole call, despite two setup GETs inside it
        assert_equal 1, fake.paths.count('/api/tenant/session')
        assert_equal 'sid-1', fake.find('/api/setup/drplan')[:session]
    end

end

class BlueprintExecutionStateTest < Minitest::Test

    # Verbatim shape from a live appliance. Note there is no "recoveryStatus"
    # on drPlan -- the state lives on lastExecution.
    def entry(exec_status, exec_id = 'ex-1', bp_id = 'bp-1', type = 'convert')
        {
            'drPlan'        => { '_id' => bp_id, 'name' => 'multidisk',
                                 'activeSite' => 'source', 'vmSuccessCount' => 0 },
            'lastExecution' => exec_status.nil? ? nil : { '_id' => exec_id,
                                                          'status' => exec_status,
                                                          'type' => type },
            'lastPrepareVmExecution' => nil
        }
    end

    def state_helper(status_body)
        helper_with(SETUP_ROUTES.merge(NetAppShift::Helper::PATH_BLUEPRINT_STATUS => status_body))
    end

    def test_completed_conversion
        helper, fake = state_helper([entry(NetAppShift::Helper::STATE_SUCCESS)])
        state = helper.blueprint_execution_state('multidisk')

        assert state[:complete]
        refute state[:running]
        refute state[:failed]
        assert_equal 'ex-1', state[:execution_id]
        assert_equal 'convert', state[:type]
        assert_equal NetAppShift::Helper::RECOVERY_PORT,
                     fake.find(NetAppShift::Helper::PATH_BLUEPRINT_STATUS)[:port]
    end

    def test_failed_execution
        helper, = state_helper([entry(NetAppShift::Helper::STATE_FAILED)])
        state = helper.blueprint_execution_state('multidisk')

        assert state[:failed]
        refute state[:complete]
        refute state[:running]
    end

    def test_in_flight_execution_is_running
        helper, = state_helper([entry(2)])
        state = helper.blueprint_execution_state('multidisk')

        assert state[:running]
        refute state[:complete]
        refute state[:failed]
        assert_equal 'ex-1', state[:execution_id]
    end

    def test_never_executed_returns_nil
        helper, = state_helper([entry(nil)])
        assert_nil helper.blueprint_execution_state('multidisk')
    end

    def test_absent_blueprint_returns_nil
        helper, = state_helper([entry(NetAppShift::Helper::STATE_SUCCESS, 'ex-9', 'bp-other')])
        assert_nil helper.blueprint_execution_state('multidisk')
    end

    def test_empty_list_returns_nil
        helper, = state_helper([])
        assert_nil helper.blueprint_execution_state('multidisk')
    end

    def test_tolerates_list_envelope
        helper, = state_helper('list' => [entry(NetAppShift::Helper::STATE_SUCCESS)])
        assert helper.blueprint_execution_state('multidisk')[:complete]
    end

    def test_tolerates_junk_entries
        helper, = state_helper(['nonsense', nil, entry(NetAppShift::Helper::STATE_SUCCESS)])
        assert helper.blueprint_execution_state('multidisk')[:complete]
    end

end

class WaitForCompletionTest < Minitest::Test

    S = NetAppShift::Helper::STATE_SUCCESS
    F = NetAppShift::Helper::STATE_FAILED

    EXECUTIONS = '/api/recovery/execution?filter=%7B%22drPlan._id%22%3A%22bp-1%22%7D'.freeze

    def record(status)
        { 'list' => [{ '_id' => 'ex-1', 'status' => status }, { '_id' => 'ex-0', 'status' => S }] }
    end

    # statuses: the execution's own status on each poll; the steps stay at
    # "one done, one running" unless given.
    def waiter(statuses, step_bodies = [steps(S, 2)])
        helper_with(SETUP_ROUTES.merge(EXECUTIONS                             => sequence(*statuses.map {|s| record(s) }),
                                       %r{/api/recovery/execution/.*/steps}   => sequence(*step_bodies)))
    end

    def test_returns_when_the_execution_succeeds
        helper, = waiter([S], [steps(S, S)])
        result = helper.wait_for_completion('multidisk', 'ex-1')

        assert_equal 'complete', result[:status]
        assert_equal 2, result[:steps].length
    end

    # Shift adds steps as it goes, so all listed steps done isn't the end.
    def test_finished_steps_alone_are_not_the_end
        helper, fake = waiter([2, 2, S], [steps(S, S)])

        assert_equal 'complete', helper.wait_for_completion('multidisk', 'ex-1')[:status]
        assert_equal 3, fake.paths.count(EXECUTIONS)
    end

    R = NetAppShift::Helper::STATE_RUNNING

    def listening(helper)
        said = []
        helper.instance_variable_set(:@notify, ->(m) { said << m })
        said
    end

    # A step is announced when it starts, not again on every poll.
    def test_each_step_is_said_once_when_it_starts
        helper, = waiter([2, 2, 2, S], [steps(S, R), steps(S, R), steps(S, S, R)])
        said = listening(helper)

        helper.wait_for_completion('multidisk', 'ex-1')

        assert_equal 2, said.length
        assert_match(/\AShift: step 1 \(\d+s\)\z/, said[0])
        assert_match(/\AShift: step 2 \(\d+s\)\z/, said[1])
    end

    # In a batch the per-VM steps run in parallel under one step, and those
    # are the ones worth naming.
    def test_innermost_running_steps_are_named
        helper, = helper_with({})
        said = listening(helper)
        parent = { 'description' => 'Converting VMDK disks (in parallel)', 'status' => R, 'childStepIds' => %w[a b] }
        vms    = %w[web01 db01].map {|vm| { 'description' => "Converting disk for VM - #{vm}", 'status' => R } }

        helper.send(:report_progress, [parent] + vms, 5)

        assert_equal ['Shift: Converting disk for VM - web01 (5s)', 'Shift: Converting disk for VM - db01 (5s)'], said
    end

    def test_long_step_gets_a_reminder
        helper, = helper_with({})
        said = listening(helper)
        step = [{ 'description' => 'Converting disk for VM - web01', 'status' => R }]

        [10, 200, 320].each {|t| helper.send(:report_progress, step, t) }

        assert_equal ['Shift: Converting disk for VM - web01 (10s)',
                      'Shift: still Converting disk for VM - web01 (5m20s)'], said
    end

    def test_raises_naming_the_failed_step
        helper, = waiter([F], [steps(S, F)])

        err = assert_raises(NetAppShift::OperationError) { helper.wait_for_completion('multidisk', 'ex-1') }

        assert_includes err.message, 'step 1'
        assert_includes err.message, 'ex-1'
    end

    def test_overall_timeout
        helper, = waiter([2])

        err = assert_raises(NetAppShift::OperationError) do
            helper.wait_for_completion('multidisk', 'ex-1', :timeout => 1e-9)
        end

        assert_includes err.message, 'Timed out'
    end

    def test_nil_timeout_keeps_waiting
        helper, = waiter([2, 2, 2, 2, S])
        assert_equal 'complete', helper.wait_for_completion('multidisk', 'ex-1', :timeout => nil)[:status]
    end

end

class ComplianceCheckTest < Minitest::Test

    CHECK   = '/api/setup/compliance/bluePrint/bp-1/checkrequest'.freeze
    STATUS  = '/api/setup/compliance/bluePrint/bp-1/finalstatus'.freeze
    RESULTS = '/api/setup/compliance/bluePrint/bp-1/results'.freeze
    NEVER   = -> { raise NetAppShift::OperationError.new('ESFCOMPRES002', :http_status => 500) }

    def check(name, ok, failed = [])
        { 'checkName' => name, 'status' => ok, 'message' => "#{name} message", 'failedResources' => failed }
    end

    def status(value, at)
        { 'drPlan' => { '_id' => 'bp-1' }, 'lastComplianceStatus' => value, 'timestamp' => at }
    end

    # finalstatus: before the request, then on each poll. What the appliance
    # does: the POST only queues, finalstatus changes once it's done.
    def compliance_helper(results, statuses: [NEVER, status('pass', 't1')])
        replies = statuses.dup
        helper_with(SETUP_ROUTES.merge(CHECK   => { 'status' => 'pending', 'complianceCheckId' => 'cc-1' },
                                       STATUS  => -> { r = replies.length > 1 ? replies.shift : replies.first
                                                       r.respond_to?(:call) ? r.call : r },
                                       RESULTS => results),
                    :timeouts => { :compliance_settle => 0 })
    end

    def test_passing_checks_pass
        helper, fake = compliance_helper([{ 'sourceCheckResult' => [check('check_source_virtenv_credentials', true)],
                                            'targetCheckResult' => [] }])

        assert_equal [], helper.run_compliance_check('multidisk')
        assert_equal ['POST'], fake.calls.select {|c| c[:path] == CHECK }.map {|c| c[:verb] }
    end

    # Polled until finalstatus has a new timestamp, so an earlier check's
    # result isn't mistaken for this one.
    def test_waits_for_a_new_result
        helper, fake = compliance_helper([], :statuses => [status('pass', 't0'), status('pass', 't0'),
                                                            status('pending', 't1'), status('pass', 't1')])

        helper.run_compliance_check('multidisk')

        assert_equal 4, fake.paths.count(STATUS)
    end

    def test_failed_checks_are_named
        helper, = compliance_helper([{ 'sourceCheckResult' => [check('check_source_vms_registered', false,
                                                                     [{ 'resourceName' => 'web01' }]),
                                                               check('check_source_virtenv_credentials', true)] }],
                                    :statuses => [NEVER, status('fail', 't1')])

        err = assert_raises(NetAppShift::OperationError) { helper.run_compliance_check('multidisk') }

        assert_includes err.message, 'source: check_source_vms_registered: check_source_vms_registered message (web01)'
        refute_includes err.message, 'virtenv_credentials'
    end

    # Shift converts powered-off VMs fine, so that check only warns.
    def test_powered_off_vms_only_warn
        off = { 'resourceName' => 'win01', 'additionalDetails' => { 'powerState' => 'POWERED_OFF' } }
        helper, = compliance_helper([{ 'sourceCheckResult' => [check('check_source_vms_power_state', false, [off])] }],
                                    :statuses => [NEVER, status('partially passed', 't1')])

        warnings = helper.run_compliance_check('multidisk')

        assert_equal 1, warnings.length
        assert_includes warnings.first, '(win01, powerState POWERED_OFF)'
    end

    def test_non_pass_without_failed_checks_fails
        helper, = compliance_helper([], :statuses => [NEVER, status('error', 't1')])

        err = assert_raises(NetAppShift::OperationError) { helper.run_compliance_check('multidisk') }
        assert_includes err.message, "came back 'error'"
    end

    def test_gives_up_if_it_never_finishes
        helper, = compliance_helper([], :statuses => [NEVER, NEVER])
        helper.instance_variable_set(:@timeouts, helper.instance_variable_get(:@timeouts).merge(:compliance_timeout => 0))

        err = assert_raises(NetAppShift::OperationError) { helper.run_compliance_check('multidisk') }
        assert_includes err.message, 'did not finish'
    end

end

class TriggerConversionTest < Minitest::Test

    def trigger_helper(response)
        helper_with(SETUP_ROUTES.merge(%r{/execution\z} => response))
    end

    def test_returns_execution_id_from_the_convert_path
        helper, fake = trigger_helper('_id' => 'ex-77')

        assert_equal 'ex-77', helper.trigger_conversion('multidisk')
        # The old /drPlan/ path answers ERSCSTEX019 for every convert.
        assert_includes fake.paths, '/api/recovery/bluePrint/bp-1/convert/execution'
        assert_equal NetAppShift::Helper::RECOVERY_PORT, fake.find('/execution')[:port]
    end

    # Exactly what the UI sends.
    def test_sends_an_empty_body_by_default
        helper, fake = trigger_helper('_id' => 'ex-77')
        helper.trigger_conversion('multidisk')

        assert_equal({}, fake.find('/execution')[:body])
    end

    def executions(fake)
        fake.calls.select {|c| c[:path].end_with?('/execution') }.map {|c| c[:body] }
    end

    # Powered-off VMs: the flag isn't sent even when allowed, as the UI
    # wouldn't send it either.
    def test_override_is_not_sent_when_nothing_is_running
        helper, fake = trigger_helper('_id' => 'ex-77')
        helper.trigger_conversion('multidisk', :ignore_powered_on => true)

        assert_equal [{}], executions(fake)
    end

    # Running VMs: Shift warns first, then the request is resent with the flag.
    def test_override_is_resent_after_the_powered_on_warning
        replies = [-> { raise NetAppShift::PoweredOnVms.new('running', :code => 'ERSCSTEX022') },
                   -> { { '_id' => 'ex-78' } }]
        helper, fake = trigger_helper(-> { replies.shift.call })

        assert_equal 'ex-78', helper.trigger_conversion('multidisk', :ignore_powered_on => true)
        assert_equal [{}, { 'ignorePoweredOnVms' => true }], executions(fake)
    end

    def test_powered_on_warning_is_raised_without_the_override
        helper, fake = trigger_helper(-> { raise NetAppShift::PoweredOnVms.new('running', :code => 'ERSCSTEX022') })

        assert_raises(NetAppShift::PoweredOnVms) { helper.trigger_conversion('multidisk') }
        assert_equal [{}], executions(fake)
    end

    def test_finds_a_nested_execution_id
        helper, = trigger_helper('execution' => { '_id' => 'ex-nested' })
        assert_equal 'ex-nested', helper.trigger_conversion('multidisk')
    end

    def test_missing_execution_id_raises
        helper, = trigger_helper({})

        err = assert_raises(NetAppShift::OperationError) { helper.trigger_conversion('multidisk') }
        assert_includes err.message, 'no execution id'
    end

end

# Fake Net::HTTPResponse for the error-translation layer
FakeResponse = Struct.new(:code, :body) do
    def is_a?(klass)
        klass == Net::HTTPSuccess ? false : super
    end
end

class ApiErrorTranslationTest < Minitest::Test

    # Verbatim body from a real appliance, trimmed. Note their "succesful"
    # typo -- never match on it.
    ERSCSTEX009_BODY = {
        'level'   => 'error',
        'message' => 'ERSCSTEX009: The -convert execution is succesful for Blueprint ' \
                     '- 588314a3. No further execution is allowed.',
        'errors'  => [{
            'code'    => 'ERSCSTEX009',
            'message' => 'ERSCSTEX009: The -convert execution is succesful for ' \
                         'Blueprint - 588314a3. No further execution is allowed.',
            'level'   => 'error'
        }]
    }.freeze

    def raise_for(code, body)
        helper = NetAppShift::Helper.allocate
        helper.send(:raise_api_error, FakeResponse.new(code, body), '/some/path')
    end

    def test_already_executed_is_its_own_error
        err = assert_raises(NetAppShift::AlreadyExecuted) do
            raise_for('500', JSON.generate(ERSCSTEX009_BODY))
        end

        assert_equal 'ERSCSTEX009', err.code
        assert_equal 500, err.http_status
        assert_includes err.message, 'No further execution is allowed'
    end

    # Copied from a real appliance response, VMs already converted by an
    # earlier blueprint.
    def test_vms_already_converted_is_already_executed
        body = { 'errors' => [{ 'code' => 'ERSCSTEX019',
                                'message' => 'ERSCSTEX019: An error occured while composing workflow, ' \
                                             'all vms are already successful for requested workflow' }] }

        err = assert_raises(NetAppShift::AlreadyExecuted) { raise_for('500', JSON.generate(body)) }

        assert_equal 'ERSCSTEX019', err.code
    end

    def test_already_executed_detected_without_a_code
        body = { 'message' => 'No further execution is allowed.' }

        assert_raises(NetAppShift::AlreadyExecuted) { raise_for('500', JSON.generate(body)) }
    end

    # Verbatim from a live appliance. Note the top-level message is their
    # "[object Object]" bug, and the VM names live in a *second* error object.
    ERSCSTEX022_BODY = {
        'level'   => 'error',
        'message' => '[object Object]',
        'errors'  => [
            {
                'uid'     => 'c268a134-68f0-4fda-b22d-64731cd4df48',
                'code'    => 'ERSCSTEX022',
                'message' => "ERSCSTEX022: Cannot execute the 'convert' action - as some " \
                             'VMs are still powered on. Powered on VMs - ' \
                             'u2505-oneswap-test_netappshift,oneswap-shift-multidisk',
                'level'   => 'error'
            },
            {
                'executionType'     => 'convert',
                'poweredOnVmNames'  => ['u2505-oneswap-test_netappshift',
                                        'oneswap-shift-multidisk'],
                'poweredOffVmNames' => [],
                'code'              => '',
                'message'           => '[object Object]'
            }
        ]
    }.freeze

    def test_powered_on_vms_is_its_own_error_carrying_the_names
        err = assert_raises(NetAppShift::PoweredOnVms) do
            raise_for('500', JSON.generate(ERSCSTEX022_BODY))
        end

        assert_equal 'ERSCSTEX022', err.code
        assert_equal 500, err.http_status
        assert_equal ['u2505-oneswap-test_netappshift', 'oneswap-shift-multidisk'],
                     err.vm_names
        # the readable message, not the "[object Object]" top-level one
        assert_includes err.message, 'still powered on'
        refute_includes err.message, '[object Object]'
    end

    def test_other_errors_surface_the_appliance_message
        body = { 'errors' => [{ 'code' => 'ERAUTH001', 'message' => 'Session expired' }] }

        err = assert_raises(NetAppShift::OperationError) { raise_for('401', JSON.generate(body)) }

        refute_kind_of NetAppShift::AlreadyExecuted, err
        assert_includes err.message, 'Session expired'
        assert_includes err.message, '401'
        assert_equal 'ERAUTH001', err.code
    end

    def test_non_json_body_still_raises_usefully
        err = assert_raises(NetAppShift::OperationError) { raise_for('502', '<html>bad gateway</html>') }

        assert_includes err.message, '502'
        assert_includes err.message, 'bad gateway'
    end

end

class ConvertedDisksTest < Minitest::Test

    def bare
        NetAppShift::Helper.allocate
    end

    def test_single_disk
        Dir.mktmpdir do |mount|
            File.write(File.join(mount, 'web01.qcow2'), 'x')
            assert_equal [File.join(mount, 'web01.qcow2')], bare.converted_disks('web01', mount, 1)
        end
    end

    def test_multi_disk_ordering
        Dir.mktmpdir do |mount|
            ['multi.qcow2', 'multi_1.qcow2', 'multi_2.qcow2'].each do |f|
                File.write(File.join(mount, f), 'x')
            end

            assert_equal ['multi.qcow2', 'multi_1.qcow2', 'multi_2.qcow2'],
                         bare.converted_disks('multi', mount, 3).map {|d| File.basename(d) }
        end
    end

    def test_missing_disks_named_in_error
        Dir.mktmpdir do |mount|
            File.write(File.join(mount, 'web01.qcow2'), 'x')

            err = assert_raises(NetAppShift::Error) { bare.converted_disks('web01', mount, 2) }
            assert_includes err.message, 'web01_1.qcow2'
        end
    end

    def test_does_not_glob_similar_names
        Dir.mktmpdir do |mount|
            File.write(File.join(mount, 'web01-old.qcow2'), 'x')
            assert_raises(NetAppShift::Error) { bare.converted_disks('web01', mount, 1) }
        end
    end

    # Right after a conversion the disk can show up a bit late on the mount.
    def test_waits_for_a_disk_that_shows_up_late
        Dir.mktmpdir do |mount|
            helper = bare
            said   = []
            helper.instance_variable_set(:@notify, ->(m) { said << m })
            helper.define_singleton_method(:sleep) {|_s| File.write(File.join(mount, 'web01.qcow2'), 'x') }

            assert_equal [File.join(mount, 'web01.qcow2')], helper.converted_disks('web01', mount, 1, :wait => 60)
            assert_equal ["Waiting for web01.qcow2 to show up on #{mount}..."], said
        end
    end

    def test_gives_up_after_the_wait
        Dir.mktmpdir do |mount|
            helper = bare
            helper.instance_variable_set(:@notify, ->(_m) {})
            helper.define_singleton_method(:sleep) {|_s| nil }

            err = assert_raises(NetAppShift::Error) { helper.converted_disks('web01', mount, 1, :wait => 1e-6) }
            assert_includes err.message, 'web01.qcow2'
        end
    end

    def test_rejects_non_positive_count
        assert_raises(ArgumentError) { bare.converted_disks('web01', '/mnt', 0) }
    end

end

# ---------------------------------------------------------------------- #
# Building a blueprint. Fixtures are trimmed down from real appliance    #
# responses for UI-created sites, VMs and datastores.                    #
# ---------------------------------------------------------------------- #

ONTAP = { '_id' => 'se-1', 'credentials' => { 'endPoint' => '192.0.2.229' } }.freeze

SOURCE_SITE = {
    '_id' => 'site-src', 'name' => 'vcenter-source', 'hypervisor' => 'vmware',
    'sitePurpose' => { 'key' => 'source' },
    'virtualizationEnvironments' => [{ '_id' => 've-src', 'credentials' => { 'endPoint' => '192.0.2.40' } }],
    'storageEnvironments' => [ONTAP]
}.freeze

TARGET_SITE = {
    '_id' => 'site-dst', 'name' => 'OpenNebula Frontend', 'hypervisor' => 'kvm',
    'sitePurpose' => { 'key' => 'target' },
    'virtualizationEnvironments' => [{ '_id' => 've-dst', 'credentials' => { 'endPoint' => '' } }],
    'storageEnvironments' => [ONTAP]
}.freeze

def site_routes(*sites)
    routes = { '/api/setup/site' => { 'list' => sites.map {|s| { '_id' => s['_id'] } } } }
    sites.each {|s| routes["/api/setup/site/#{s['_id']}"] = s }
    routes
end

SITES = { :source_site => 'site-src', :source_virt_env => 've-src', :source_name => 'vcenter-source',
          :target_site => 'site-dst', :target_virt_env => 've-dst',
          :target_name => 'OpenNebula Frontend' }.freeze

SOURCE_VMS_PATH = '/api/setup/vm?siteId=site-src&virtEnvId=ve-src'.freeze
RESOURCES_PATH  = '/api/setup/site/site-src/virtEnv/ve-src/resource'.freeze
DISCOVERY_PATH  = '/api/setup/source/discovery?siteId=site-src&virtEnvId=ve-src'.freeze

def source_vm(id, name, datastore: 'netapp-01-datastore', held: false, disks: 1)
    { '_id' => id, 'name' => name, 'powerState' => 'POWERED_ON', 'protected' => held,
      'providerParams' => { 'vmDisks' => Array.new(disks) { { 'datastoreName' => datastore } } } }
end

RESOURCES = { 'list' => [
    { 'resourceType' => 'datastore', 'name' => 'netapp-01-datastore',
      'providerParams' => { 'type' => 'NFS',
                            'storage' => { 'remoteHost' => '192.0.2.221',
                                           'remotePath' => '/vol_ds01' } } },
    { 'resourceType' => 'datastore', 'name' => 'ssd-datastore',
      'providerParams' => { 'type' => 'VMFS', 'storage' => { 'lunSerialNumber' => 't10.x' } } },
    { 'resourceType' => 'network', 'name' => 'vms', 'providerParams' => { 'type' => 'STANDARD_PORTGROUP' } }
] }.freeze

class ConversionSitesTest < Minitest::Test

    def test_matches_the_source_by_vcenter_and_the_target_by_ontap
        helper, = helper_with(site_routes(SOURCE_SITE, TARGET_SITE))

        assert_equal SITES, helper.conversion_sites('192.0.2.40')
    end

    def test_vcenter_match_ignores_case_and_spaces
        site = SOURCE_SITE.merge('virtualizationEnvironments' =>
                                 [{ '_id' => 've-src', 'credentials' => { 'endPoint' => 'VC.lab' } }])
        helper, = helper_with(site_routes(site, TARGET_SITE))

        assert_equal 've-src', helper.conversion_sites(' vc.LAB ')[:source_virt_env]
    end

    def test_unknown_vcenter_lists_the_source_sites
        helper, = helper_with(site_routes(SOURCE_SITE, TARGET_SITE))

        err = assert_raises(NetAppShift::OperationError) { helper.conversion_sites('10.9.9.9') }

        assert_includes err.message, 'vcenter-source (192.0.2.40)'
    end

    # The UI reused the source's ONTAP for the target. One added separately
    # would have its own id, so we match on the endpoint instead.
    def test_target_matched_by_ontap_endpoint_not_id
        target = TARGET_SITE.merge('storageEnvironments' =>
                                   [{ '_id' => 'se-2', 'credentials' => { 'endPoint' => '192.0.2.229' } }])
        helper, = helper_with(site_routes(SOURCE_SITE, target))

        assert_equal 'site-dst', helper.conversion_sites('192.0.2.40')[:target_site]
    end

    # A target site has no ONTAP until its first resource group.
    def test_new_target_without_ontap_is_used
        target = TARGET_SITE.merge('storageEnvironments' => [{ 'credentials' => { 'endPoint' => '' } }])
        helper, = helper_with(site_routes(SOURCE_SITE, target))

        assert_equal 'site-dst', helper.conversion_sites('192.0.2.40')[:target_site]
    end

    def test_target_on_the_source_ontap_wins_over_a_new_one
        blank = TARGET_SITE.merge('_id' => 'site-new', 'storageEnvironments' => [])
        helper, = helper_with(site_routes(SOURCE_SITE, blank, TARGET_SITE))

        assert_equal 'site-dst', helper.conversion_sites('192.0.2.40')[:target_site]
    end

    def test_target_on_another_ontap_is_not_used
        other = TARGET_SITE.merge('storageEnvironments' => [{ 'credentials' => { 'endPoint' => '192.0.2.99' } }])
        helper, = helper_with(site_routes(SOURCE_SITE, other))

        assert_raises(NetAppShift::OperationError) { helper.conversion_sites('192.0.2.40') }
    end

    # Listing only needs the source site.
    def test_source_site_without_a_target
        helper, = helper_with(site_routes(SOURCE_SITE))

        sites = helper.source_site('192.0.2.40')

        assert_equal 'site-src', sites[:source_site]
        assert_nil sites[:target_name]
    end

    def test_missing_source_site_is_its_own_error
        helper, = helper_with(site_routes(TARGET_SITE))

        assert_raises(NetAppShift::MissingSite) { helper.source_site('192.0.2.40') }
        assert_raises(NetAppShift::MissingSite) { helper.conversion_sites('192.0.2.40') }
    end

    def test_missing_kvm_target_raises
        hyperv = TARGET_SITE.merge('hypervisor' => 'hyperv')
        helper, = helper_with(site_routes(SOURCE_SITE, hyperv))

        err = assert_raises(NetAppShift::OperationError) { helper.conversion_sites('192.0.2.40') }

        assert_includes err.message, 'KVM'
    end

    def test_ambiguous_target_raises
        other = TARGET_SITE.merge('_id' => 'site-dst2', 'name' => 'Second')
        helper, = helper_with(site_routes(SOURCE_SITE, TARGET_SITE, other))

        err = assert_raises(NetAppShift::OperationError) { helper.conversion_sites('192.0.2.40') }

        assert_includes err.message, 'OpenNebula Frontend, Second'
    end

end

class ResourceGroupsTest < Minitest::Test

    GROUP = { 'list' => [{ 'name' => 'rg_test', 'vms' => [{ '_id' => 'vm-1' }] }] }.freeze

    def test_groups_by_vm_name
        helper, fake = helper_with(SOURCE_VMS_PATH => { 'list' => [source_vm('vm-1', 'web01'),
                                                                   source_vm('vm-2', 'db01')] },
                                   '/api/setup/protectionGroup' => GROUP)

        assert_equal({ 'web01' => 'rg_test', 'db01' => nil }, helper.resource_groups(SITES, ['web01', 'db01']))
        assert_empty fake.paths('POST') - FakeAppliance::SESSION.keys
    end

    # vCenter has a VM Shift hasn't seen yet
    def test_vm_only_in_vcenter_triggers_a_rediscovery
        vm_lists = sequence({ 'list' => [source_vm('vm-1', 'web01')] },
                            { 'list' => [source_vm('vm-1', 'web01'), source_vm('vm-2', 'new01')] })
        helper, fake = helper_with({ SOURCE_VMS_PATH => vm_lists,
                                     DISCOVERY_PATH => { '_id' => 'disc-1' },
                                     '/api/setup/source/discovery/disc-1/steps' => steps(4, 4),
                                     '/api/setup/protectionGroup' => GROUP },
                                   :notify => ->(_m) {})

        groups = helper.resource_groups(SITES, ['web01', 'new01'])

        assert_includes fake.paths('POST'), DISCOVERY_PATH
        assert_equal({ 'web01' => 'rg_test', 'new01' => nil }, groups)
    end

    def test_rediscovery_can_be_skipped
        helper, fake = helper_with(SOURCE_VMS_PATH => { 'list' => [source_vm('vm-1', 'web01')] },
                                   '/api/setup/protectionGroup' => GROUP)

        assert_equal({ 'web01' => 'rg_test' },
                     helper.resource_groups(SITES, ['web01', 'new01'], :rediscover => false))
        refute_includes fake.paths('POST'), DISCOVERY_PATH
    end

end

class CreateConversionBlueprintTest < Minitest::Test

    def routes(vms, extra = {})
        { SOURCE_VMS_PATH              => { 'list' => vms },
          RESOURCES_PATH               => RESOURCES,
          '/api/setup/protectionGroup' => { '_id' => 'rg-new' },
          '/api/setup/drplan'          => { '_id' => 'bp-new' } }.merge(extra)
    end

    def create(helper, names = %w[web01 db01], **kw)
        helper.create_conversion_blueprint('oneswap-x', SITES, names, **kw)
    end

    def posted(fake, path)
        fake.calls.find {|c| c[:verb] == 'POST' && c[:path] == path }&.dig(:body)
    end

    # POSTs, not counting session open/close
    def writes(fake)
        fake.paths('POST').reject {|p| p.start_with?('/api/tenant/session') }
    end

    def test_creates_the_group_then_the_blueprint
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01'), source_vm('vm-2', 'db01')]))

        result = create(helper)

        assert_equal 'bp-new', result[:blueprint_id]
        assert_equal 'oneswap-x-bp', result[:blueprint_name]
        assert_equal 'rg-new', result[:resource_group_id]
        assert_equal 'oneswap-x-rg', result[:resource_group_name]
        assert_equal '192.0.2.221:/vol_ds01', result[:export]
        assert_equal ['/api/setup/protectionGroup', '/api/setup/drplan'], writes(fake)
    end

    def test_resource_group_payload
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01'), source_vm('vm-2', 'db01')]))
        create(helper)

        rg = posted(fake, '/api/setup/protectionGroup')

        assert_equal 'oneswap-x-rg', rg['name']
        assert_equal({ '_id' => 'site-src' }, rg['sourceSite'])
        assert_equal({ '_id' => 've-src' }, rg['sourceVirtEnv'])
        assert_equal [{ '_id' => 'vm-1' }, { '_id' => 'vm-2' }], rg['vms']
        assert_equal 'clone_based_conversion', rg['migrationMode']

        plan = rg['replicationPlan']
        assert_equal({ '_id' => 'site-dst' }, plan['targetSite'])
        assert_equal({ '_id' => 've-dst' }, plan['targetVirtEnv'])
        assert_equal 'clone', plan['snapshotType']
        # Same as the UI stores "Custom" + volume name, i.e. the volume root.
        assert_equal [{ 'datastoreName' => 'netapp-01-datastore', 'volumeName' => 'vol_ds01',
                        'volumePath' => 'vol_ds01', 'qtreeName' => 'custom' }],
                     plan['datastoreQtreeMapping']
    end

    def test_blueprint_payload
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')]))
        create(helper, ['web01'])

        bp = posted(fake, '/api/setup/drplan')

        assert_equal 'oneswap-x-bp', bp['name']
        assert_equal({ '_id' => 'site-dst' }, bp['targetSite'])
        assert_equal({ '_id' => 've-dst' }, bp['targetVirtEnv'])
        assert_equal [{ '_id' => 'rg-new' }], bp['protectionGroups']
        assert_equal true, bp['overridePrepareVM']
        assert_equal 'qcow', bp['targetDiskFormat']
        assert_equal [], bp['serviceAccounts']
        assert_equal 'do_not_config', bp['ipConfig']['type']
    end

    # Without vmSettings every convert fails with ERSCSTEX019, so each VM gets
    # the entry the UI would write, filled in from Shift's record of it.
    def test_blueprint_has_vm_settings_like_the_ui
        net = { 'name' => 'vms', 'uuid' => ['nw->env-1->vms_STANDARD_PORTGROUP'].pack('m0'), 'vlanId' => 0 }
        vm  = source_vm('vm-1', 'web01').merge('numCPUs' => 2, 'memoryMB' => 4096)
        vm['providerParams'].merge!('networks' => [net], 'host' => { 'uuid' => 'host-uuid', 'name' => 'esx01' })
        helper, fake = helper_with(routes([vm]))
        create(helper, ['web01'])

        settings = posted(fake, '/api/setup/drplan')['vmSettings']

        assert_equal 1, settings.length
        assert_equal({ '_id' => 'vm-1' }, settings.first['vm'])
        # Required by Shift on create ("name should be a string" without it).
        assert_equal 'web01', settings.first['name']
        assert_equal [2, 4096], settings.first.values_at('numCPUs', 'memoryMB')
        assert_equal [{ 'name' => 'vms', 'uuid' => net['uuid'], 'vlanId' => 0,
                        'portGroupType' => 'STANDARD_PORTGROUP',
                        'hostName' => { 'uuid' => 'host-uuid', 'name' => 'esx01' } }],
                     settings.first['networkDetails']
        assert_equal 'dynamic', settings.first['ipAllocType']
    end

    # For --dry-run: what creating the blueprint would find, writing nothing.
    def test_conversion_plan_reports_without_writing
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')]))

        plan = helper.conversion_plan(SITES, ['web01', 'new01'])

        assert_equal ['new01'], plan[:undiscovered]
        assert_equal ['web01'], plan[:running]
        assert_nil plan[:held]
        assert_equal 'netapp-01-datastore', plan[:datastore]
        assert_equal '192.0.2.221:/vol_ds01', plan[:export]
        assert_empty writes(fake)
    end

    def test_volume_override
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')]))
        create(helper, ['web01'], :volume => 'vol_real')

        mapping = posted(fake, '/api/setup/protectionGroup')['replicationPlan']['datastoreQtreeMapping']

        assert_equal 'vol_real', mapping.first['volumeName']
        assert_equal 'vol_real', mapping.first['volumePath']
    end

    def test_vm_already_in_a_group_is_refused_before_creating
        vms = [source_vm('vm-1', 'web01', :held => true), source_vm('vm-2', 'db01')]
        helper, fake = helper_with(routes(vms, '/api/setup/protectionGroup' => {
                                              'list' => [{ 'name' => 'rg_test', 'vms' => [{ '_id' => 'vm-1' }] }]
                                          }))

        err = assert_raises(NetAppShift::OperationError) { create(helper) }

        assert_includes err.message, "web01 (resource group 'rg_test')"
        assert_empty writes(fake)
    end

    # Retrying the same batch should say which blueprint to pass.
    def test_refusal_names_the_blueprint_of_the_group
        vms = [source_vm('vm-1', 'web01', :held => true)]
        helper, = helper_with(routes(vms,
                                     '/api/setup/protectionGroup' => {
                                         'list' => [{ '_id' => 'rg-old', 'name' => 'oneswap-a-rg',
                                                      'vms' => [{ '_id' => 'vm-1' }] }]
                                     },
                                     '/api/setup/drplan' => {
                                         'list' => [{ '_id' => 'bp-old', 'name' => 'oneswap-a-bp',
                                                      'protectionGroups' => [{ '_id' => 'rg-old' }] }]
                                     }))

        err = assert_raises(NetAppShift::OperationError) { create(helper, ['web01']) }

        assert_includes err.message,
                        "web01 (resource group 'oneswap-a-rg', blueprint 'oneswap-a-bp' (bp-old))"
    end

    def test_vms_on_several_datastores_are_refused
        vms = [source_vm('vm-1', 'web01'), source_vm('vm-2', 'db01', :datastore => 'other-ds')]
        helper, fake = helper_with(routes(vms))

        err = assert_raises(NetAppShift::OperationError) { create(helper) }

        assert_includes err.message, 'netapp-01-datastore, other-ds'
        assert_empty writes(fake)
    end

    def test_non_nfs_datastore_is_refused
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01', :datastore => 'ssd-datastore')]))

        err = assert_raises(NetAppShift::OperationError) { create(helper, ['web01']) }

        assert_includes err.message, 'VMFS'
        assert_empty writes(fake)
    end

    def test_undiscovered_vm_triggers_one_rediscovery
        vm_lists = sequence({ 'list' => [source_vm('vm-1', 'web01')] },
                            { 'list' => [source_vm('vm-1', 'web01'), source_vm('vm-2', 'db01')] })
        helper, fake = helper_with(routes([], SOURCE_VMS_PATH => vm_lists,
                                          DISCOVERY_PATH => { '_id' => 'disc-1' },
                                          '/api/setup/source/discovery/disc-1/steps' => steps(4, 4)))

        create(helper)

        assert_includes writes(fake), DISCOVERY_PATH
        assert_equal [{ '_id' => 'vm-1' }, { '_id' => 'vm-2' }],
                     posted(fake, '/api/setup/protectionGroup')['vms']
    end

    def test_vm_missing_after_rediscovery_raises
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')],
                                          DISCOVERY_PATH => { '_id' => 'disc-1' },
                                          '/api/setup/source/discovery/disc-1/steps' => steps(4)))

        err = assert_raises(NetAppShift::OperationError) { create(helper) }

        assert_includes err.message, 'db01'
        refute_includes writes(fake), '/api/setup/protectionGroup'
    end

    def test_failed_discovery_raises
        helper, = helper_with(routes([source_vm('vm-1', 'web01')],
                                     DISCOVERY_PATH => { '_id' => 'disc-1' },
                                     '/api/setup/source/discovery/disc-1/steps' => steps(4, 5)))

        err = assert_raises(NetAppShift::OperationError) { create(helper) }

        assert_includes err.message, 'discovery'
        assert_includes err.message, 'step 1'
    end

    # The group already holds the VMs and a VM can only be in one group.
    # The group would hold the VMs and block a retry, so it goes again.
    def test_failed_blueprint_deletes_the_group_again
        failing = -> { raise NetAppShift::OperationError, 'Shift API /api/setup/drplan returned 400: bad' }
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')],
                                          '/api/setup/drplan'                => failing,
                                          '/api/setup/protectionGroup/rg-new' => {}))

        err = assert_raises(NetAppShift::OperationError) { create(helper, ['web01']) }

        assert_includes err.message, 'returned 400'
        assert_includes err.message, "Resource group 'oneswap-x-rg' was deleted again"
        assert_equal ['/api/setup/protectionGroup/rg-new'], fake.paths('DELETE')
    end

    def test_group_that_cannot_be_deleted_is_named
        failing = -> { raise NetAppShift::OperationError, 'Shift API /api/setup/drplan returned 400: bad' }
        refused = -> { raise NetAppShift::OperationError, 'refused' }
        helper, = helper_with(routes([source_vm('vm-1', 'web01')],
                                     '/api/setup/drplan'                => failing,
                                     '/api/setup/protectionGroup/rg-new' => refused))

        err = assert_raises(NetAppShift::OperationError) { create(helper, ['web01']) }

        assert_includes err.message, "Resource group 'oneswap-x-rg' was created"
        assert_includes err.message, 'scripts/shift_reset.rb'
    end

    def test_id_looked_up_by_name_when_the_response_has_none
        groups = sequence({}, { 'list' => [{ '_id' => 'rg-found', 'name' => 'oneswap-x-rg' }] })
        helper, fake = helper_with(routes([source_vm('vm-1', 'web01')],
                                          '/api/setup/protectionGroup' => groups))

        assert_equal 'rg-found', create(helper, ['web01'])[:resource_group_id]
        assert_equal [{ '_id' => 'rg-found' }], posted(fake, '/api/setup/drplan')['protectionGroups']
    end

end

class FindBlueprintByIdTest < Minitest::Test

    def test_blueprint_found_by_id
        helper, = helper_with(SETUP_ROUTES)

        assert_equal %w[web01 web02 db01], helper.blueprint_vm_names('bp-2')
    end

end

# Fake Shift appliance where the site list grows as sites get created.
module SiteAppliance

    VCENTER = { :endpoint => '192.0.2.40', :user => 'administrator@vsphere.local', :password => 'vp' }.freeze
    ONTAP_CREDS = { :endpoint => '192.0.2.229', :user => 'admin', :password => 'op' }.freeze

    LOGIN = { 'session' => { '_id' => 'sid-1' },
              'tenant'  => { 'connectors' => [{ '_id' => 'connector_id' }] } }.freeze

    # Each POSTed site is added to the list, like the real appliance does.
    def appliance(*existing, created: [])
        sites = existing.dup
        routes = { '/api/tenant/session' => LOGIN,
                   '/api/setup/site'     => lambda do |verb|
                       if verb == 'POST'
                           sites << created.shift
                           { '_id' => sites.last['_id'] }
                       else
                           { 'list' => sites.map {|s| { '_id' => s['_id'] } } }
                       end
                   end,
                   %r{\A/api/setup/site/} => nil }
        helper, fake = helper_with(routes)
        # Detail lookups come from the same list
        fake.instance_variable_get(:@routes)[%r{\A/api/setup/site/}] = lambda do |_verb|
            id = fake.calls.last[:path].split('/').last
            sites.find {|s| s['_id'] == id }
        end
        [helper, fake]
    end

    def site_posts(fake)
        fake.calls.select {|c| c[:verb] == 'POST' && c[:path] == '/api/setup/site' }.map {|c| c[:body] }
    end

end

class EnsureConversionSitesTest < Minitest::Test

    include SiteAppliance

    def test_existing_sites_are_used_as_they_are
        helper, fake = appliance(SOURCE_SITE, TARGET_SITE)

        assert_equal SITES, helper.ensure_conversion_sites(VCENTER, ONTAP_CREDS)
        assert_empty site_posts(fake)
    end

    def test_creates_both_sites
        helper, fake = appliance(:created => [SOURCE_SITE, TARGET_SITE])

        assert_equal SITES, helper.ensure_conversion_sites(VCENTER, ONTAP_CREDS)

        source, target = site_posts(fake)

        assert_equal 'connector_id', source['connectorId']
        assert_equal 'vmware', source['hypervisor']
        assert_equal({ '_id' => '1' }, source['sitePurpose'])
        assert_equal({ 'endPoint' => '192.0.2.40', 'loginId' => 'administrator@vsphere.local',
                       'password' => 'vp', 'skipSSLValidation' => true },
                     source['virtualizationEnvironments'].first['credentials'])
        assert_equal({ '_id' => '1' }, source['virtualizationEnvironments'].first['provider'])
        assert_equal({ 'endPoint' => '192.0.2.229', 'loginId' => 'admin', 'password' => 'op',
                       'skipSSLValidation' => true },
                     source['storageEnvironments'].first['credentials'])

        assert_equal 'kvm', target['hypervisor']
        assert_equal({ '_id' => '2' }, target['sitePurpose'])
        assert_equal({ '_id' => '4' }, target['virtualizationEnvironments'].first['provider'])
        assert_equal({ 'endPoint' => '', 'loginId' => '', 'password' => '' },
                     target['virtualizationEnvironments'].first['credentials'])
        # Left blank like the UI sends it, Shift links the source's ONTAP itself.
        assert_equal({ 'endPoint' => '', 'loginId' => '', 'password' => '', 'skipSSLValidation' => false },
                     target['storageEnvironments'].first['credentials'])
    end

    # Site creation should be printed, not just logged.
    def test_created_sites_are_announced
        helper, = appliance(:created => [SOURCE_SITE, TARGET_SITE])
        said = []
        helper.instance_variable_set(:@notify, ->(m) { said << m })

        helper.ensure_conversion_sites(VCENTER, ONTAP_CREDS)

        assert_equal 2, said.grep(/creating one/).length
        assert_equal ["Created Shift site 'oneswap-vcenter-192.0.2.40' (site-src).",
                      "Created Shift site 'oneswap-kvm-192.0.2.229' (site-dst)."], said.grep(/\ACreated/)
    end

    def test_creates_only_the_missing_target
        helper, fake = appliance(SOURCE_SITE, :created => [TARGET_SITE])

        helper.ensure_conversion_sites(VCENTER, ONTAP_CREDS)

        assert_equal ['kvm'], site_posts(fake).map {|p| p['hypervisor'] }
    end

    def test_missing_site_without_ontap_says_how_to_fix_it
        helper, fake = appliance(TARGET_SITE)

        err = assert_raises(NetAppShift::OperationError) { helper.ensure_conversion_sites(VCENTER) }

        assert_includes err.message, 'No Shift source site has vCenter 192.0.2.40'
        assert_includes err.message, '--shift-ontap-user'
        assert_empty site_posts(fake)
    end

    def test_missing_target_without_ontap_says_how_to_fix_it
        helper, = appliance(SOURCE_SITE)

        err = assert_raises(NetAppShift::OperationError) { helper.ensure_conversion_sites(VCENTER) }

        assert_includes err.message, 'hypervisor KVM'
        assert_includes err.message, '--shift-ontap'
    end

    # The read-only lookup never creates anything.
    def test_conversion_sites_does_not_create
        helper, fake = appliance(TARGET_SITE, :created => [SOURCE_SITE])

        assert_raises(NetAppShift::OperationError) { helper.conversion_sites('192.0.2.40') }
        assert_empty site_posts(fake)
    end

end

class TlsVerificationTest < Minitest::Test

    def test_self_signed_certificates_are_accepted_by_default
        helper, = helper_with

        assert_equal OpenSSL::SSL::VERIFY_NONE, helper.send(:tls_verify_mode)
    end

    def test_verification_uses_the_system_trust_store_when_asked
        helper, = helper_with({}, :verify_tls => true)

        assert_equal OpenSSL::SSL::VERIFY_PEER, helper.send(:tls_verify_mode)
    end

    # With verification on, the sites we create make Shift verify too.
    def test_created_sites_carry_the_setting
        [[false, true], [true, false]].each do |verify, skip|
            helper, = helper_with({}, :verify_tls => verify)
            helper.instance_variable_set(:@connector_id, 'connector_id')

            source = helper.send(:source_site_payload,
                                 { :endpoint => 'vc', :user => 'u', :password => 'p' },
                                 { :endpoint => 'ontap', :user => 'u', :password => 'p' })

            assert_equal skip, source['virtualizationEnvironments'].first['credentials']['skipSSLValidation']
            assert_equal skip, source['storageEnvironments'].first['credentials']['skipSSLValidation']
        end
    end

end

class SiteHostMatchingTest < Minitest::Test

    include SiteAppliance

    # Name resolution without DNS
    def resolving(helper, table)
        helper.define_singleton_method(:host_addresses) {|host| table.fetch(host, []) }
        helper
    end

    # Otherwise we'd create a second source site for the same vCenter.
    def test_vcenter_by_name_matches_a_site_registered_by_address
        helper, fake = appliance(SOURCE_SITE, TARGET_SITE)
        resolving(helper, 'vcenter.lab' => ['192.0.2.40'], '192.0.2.40' => ['192.0.2.40'])

        sites = helper.ensure_conversion_sites(VCENTER.merge(:endpoint => 'vcenter.lab'), ONTAP_CREDS)

        assert_equal 'site-src', sites[:source_site]
        assert_empty site_posts(fake)
    end

    def test_unrelated_hosts_do_not_match
        helper, = appliance(SOURCE_SITE, TARGET_SITE)
        resolving(helper, 'other.lab' => ['192.0.2.99'], '192.0.2.40' => ['192.0.2.40'])

        assert_raises(NetAppShift::OperationError) { helper.conversion_sites('other.lab') }
    end

    # A target on another ONTAP would never match and get recreated every run.
    def test_ontap_of_another_cluster_is_refused_before_creating_a_target
        helper, fake = appliance(SOURCE_SITE, :created => [TARGET_SITE])
        resolving(helper, {})

        err = assert_raises(NetAppShift::OperationError) do
            helper.ensure_conversion_sites(VCENTER, ONTAP_CREDS.merge(:endpoint => '192.0.2.77'))
        end

        assert_includes err.message, 'is not the ONTAP of source site'
        assert_empty site_posts(fake)
    end

end
