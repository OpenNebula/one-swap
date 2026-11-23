# -------------------------------------------------------------------------- #
# Copyright 2002-2026, OpenNebula Project, OpenNebula Systems                #
#                                                                            #
# Licensed under the Apache License, Version 2.0 (the "License"); you may    #
# not use this file except in compliance with the License. You may obtain    #
# a copy of the License at                                                   #
#                                                                            #
# http://www.apache.org/licenses/LICENSE-2.0                                 #
#                                                                            #
# Unless required by applicable law or agreed to in writing, software        #
# distributed under the License is distributed on an "AS IS" BASIS,          #
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.   #
# See the License for the specific language governing permissions and        #
# limitations under the License.                                             #
#--------------------------------------------------------------------------- #

require 'json'
require 'logger'
require 'net/http'
require 'openssl'
require 'socket'
require 'uri'

# NetApp Shift Toolkit client for OneSwap.
#
# Talks to the Shift appliance REST API directly. The endpoints, ports and
# payloads mirror NetApp's own shift-api-automation Python modules.
#
# Services live on three ports:
#
#   3698  tenant sessions
#   3700  setup      -- sites, resource groups, blueprints, compliance
#   3704  recovery   -- executions and job steps
#
# The source site (vCenter plus its ONTAP) and the KVM target site are found,
# or created once given the ONTAP credentials (#ensure_conversion_sites). Per
# batch, OneSwap either runs a blueprint the operator built in the Shift UI, or
# creates a resource group and blueprint for exactly the VMs it was asked to
# convert (#create_conversion_blueprint). It never deletes
# anything: converted disks and Shift's record of them stay until someone
# removes them in the Shift UI.
#
#   shift = NetAppShift::Helper.new(
#       :server   => 'https://10.0.0.5',
#       :username => 'admin',
#       :password => 'secret',
#       :logger   => @logger
#   )
#
#   shift.blueprint_vm_names('bp1')       # => ['web01', 'db01']
#   shift.run_compliance_check('bp1')
#   id = shift.trigger_conversion('bp1')  # raises AlreadyExecuted if it ran
#   shift.wait_for_completion('bp1', id)
#   shift.converted_disks('web01', '/mnt/shift', 2)
#   # => ['/mnt/shift/web01.qcow2', '/mnt/shift/web01_1.qcow2']
#
module NetAppShift

    class Error < StandardError; end

    # The appliance rejected a request, or answered in a shape we cannot use.
    class OperationError < Error

        attr_reader :code, :http_status

        # message is optional so `raise NetAppShift::AlreadyExecuted` works
        # like any other exception class.
        def initialize(message = nil, code: nil, http_status: nil)
            super(message)
            @code        = code
            @http_status = http_status
        end

    end

    # Shift refuses to execute a blueprint that already converted
    # successfully. For OneSwap that is a no-op rather than a failure: the
    # disks it wants are already on the datastore. Clearing the previous
    # execution is a Shift UI action (NetApp ship removeBpJobs.ps1 for it);
    # OneSwap does not clear executions.
    class AlreadyExecuted < OperationError; end

    # Shift refuses to convert while any VM in the blueprint is running,
    # unless the caller opts in to a point-in-time snapshot of the live VM.
    # Carries the names the appliance reported so the caller can act on them.
    class PoweredOnVms < OperationError

        attr_reader :vm_names

        def initialize(message = nil, code: nil, http_status: nil, vm_names: [])
            super(message, :code => code, :http_status => http_status)
            @vm_names = vm_names
        end

    end

    class Helper

        SESSION_PORT  = 3698
        SETUP_PORT    = 3700
        RECOVERY_PORT = 3704

        # The only execution type OneSwap uses. Shift also offers "migrate",
        # which builds a VM on the destination hypervisor -- not possible here,
        # because the destination is a qcow2 on an NFS export rather than a
        # hypervisor Shift can drive.
        CONVERSION = 'convert'.freeze

        # Terminal states, shared by job steps and executions. Everything else
        # means still pending or running.
        STATE_SUCCESS = 4
        STATE_FAILED  = 5

        # API paths. Collected here because the appliance is inconsistent
        # about casing -- the status collection is "drplan", the per-plan
        # execution path is "drPlan". Both are verified against a live
        # appliance; neither is a typo to be "corrected".
        PATH_SITES            = '/api/setup/site'.freeze
        PATH_BLUEPRINTS       = '/api/setup/drplan'.freeze
        PATH_RESOURCE_GROUPS  = '/api/setup/protectionGroup'.freeze
        PATH_BLUEPRINT_STATUS = '/api/recovery/drplan/status'.freeze
        PATH_VMS              = '/api/setup/vm'.freeze
        # Documented in the spec; not yet exercised against an appliance.
        PATH_SOURCE_DISCOVERY = '/api/setup/source/discovery'.freeze

        def self.path_site(site_id)
            "#{PATH_SITES}/#{site_id}"
        end

        def self.path_source_vms(site_id, virt_env_id)
            "#{PATH_VMS}?siteId=#{site_id}&virtEnvId=#{virt_env_id}"
        end

        def self.path_resources(site_id, virt_env_id)
            "#{PATH_SITES}/#{site_id}/virtEnv/#{virt_env_id}/resource"
        end

        def self.path_source_discovery(site_id, virt_env_id)
            "#{PATH_SOURCE_DISCOVERY}?siteId=#{site_id}&virtEnvId=#{virt_env_id}"
        end

        def self.path_discovery_steps(discovery_id)
            "#{PATH_SOURCE_DISCOVERY}/#{discovery_id}/steps"
        end

        def self.path_compliance_request(blueprint_id)
            "/api/setup/compliance/drplan/#{blueprint_id}/checkrequest?async=true"
        end

        # The task id goes in both the path and the query string; that is what
        # the appliance expects, odd as it reads.
        def self.path_compliance_status(task_id)
            "/api/setup/compliance/drplan/#{task_id}/checkrequest?taskId=#{task_id}"
        end

        def self.path_execution(blueprint_id, mode)
            "/api/recovery/drPlan/#{blueprint_id}/#{mode}/execution"
        end

        def self.path_execution_steps(execution_id)
            "/api/recovery/execution/#{execution_id}/steps"
        end

        # Returned when a blueprint has already been executed successfully.
        ERR_ALREADY_EXECUTED = 'ERSCSTEX009'.freeze

        # Returned when a VM in the blueprint is still running. Overridable
        # with the ignorePoweredOnVms flag, which is what the Shift UI sends
        # when its "Continue" prompt is accepted.
        ERR_VMS_POWERED_ON = 'ERSCSTEX022'.freeze

        # What the resource group and blueprint OneSwap creates carry. Taken
        # from a conversion plan built in the Shift UI and read back from the
        # appliance (Nov 2026), so they match what the UI itself stores.
        MIGRATION_MODE     = 'clone_based_conversion'.freeze
        SNAPSHOT_TYPE      = 'clone'.freeze
        TARGET_DISK_FORMAT = 'qcow'.freeze
        # The UI's "Custom" qtree choice. With the volume name as the path it
        # means the volume root, which is where Shift writes <vm>.qcow2.
        QTREE_CUSTOM       = 'custom'.freeze
        # The boot order the UI stores by default. A conversion boots nothing,
        # so the value does not matter beyond being accepted.
        BOOT_ORDER         = 3

        DEFAULTS = {
            # Per-request socket timeouts.
            :http_timeout             => 30,
            # Requesting and polling a compliance check are both slow calls.
            :compliance_timeout       => 300,
            # A freshly created blueprint needs a moment before it will pass a
            # compliance check.
            :compliance_settle        => 20,
            :compliance_poll_interval => 5,
            :compliance_poll_limit    => 24,
            # How often to re-check a running execution.
            :status_poll_interval     => 30,
            # Re-reading the source vCenter, when a requested VM is not known
            # to Shift yet.
            :discovery_timeout        => 1800,
            :discovery_poll_interval  => 10
        }.freeze

        attr_reader :logger, :server

        # @param options [Hash]
        # @option options :server   [String] appliance base URL, scheme and
        #   host only -- the service port is appended per call
        # @option options :username [String]
        # @option options :password [String]
        # @option options :logger   [Logger]
        # @option options :timeouts [Hash] overrides for DEFAULTS
        # @option options :verify_tls [Boolean] verify the appliance's
        #   certificate, and have the sites OneSwap creates verify vCenter's
        #   and ONTAP's; by default self-signed certificates are accepted
        def initialize(options = {})
            @server   = normalize_server(options[:server])
            @username = options[:username].to_s
            @password = options[:password].to_s

            if @username.empty? || @password.empty?
                raise ArgumentError, 'Shift :username and :password are required'
            end

            @logger   = options[:logger] || self.class.stdout_logger
            @timeouts = DEFAULTS.merge(options[:timeouts] || {})
            @verify_tls = options[:verify_tls] ? true : false
        end

        def self.stdout_logger
            logger = Logger.new(STDOUT)
            logger.level = Logger::INFO
            logger
        end

        # ------------------------------------------------------------------ #
        # Reads                                                               #
        # ------------------------------------------------------------------ #

        # Sites registered on the appliance. Cheap connectivity and credential
        # preflight.
        def sites
            api_session {|sid| api_list(sid, SETUP_PORT, PATH_SITES) }
        end

        # Blueprints registered on the appliance.
        def blueprints
            api_session {|sid| api_list(sid, SETUP_PORT, PATH_BLUEPRINTS) }
        end

        # VMs a blueprint covers, in resource-group order. This is what one
        # execution of it will convert.
        #
        # @return [Array<Hash>] :name, :id, :resource_group
        def blueprint_vms(blueprint_name)
            api_session do |sid|
                blueprint = find_blueprint(sid, blueprint_name)

                rg_ids = Array(blueprint['protectionGroups']).map {|rg| rg['_id'] }.compact
                groups = api_list(sid, SETUP_PORT, PATH_RESOURCE_GROUPS)
                         .select {|rg| rg_ids.include?(rg['_id']) }

                vms = groups.flat_map do |rg|
                    Array(rg['vms']).map do |vm|
                        # Logged so the fields the appliance actually returns
                        # can be surfaced as columns without guessing at them.
                        @logger.debug("NetApp Shift: blueprint VM -> #{vm.inspect}")

                        { :name           => vm['name'],
                          :id             => vm['_id'],
                          :resource_group => rg['name'] }
                    end
                end.reject {|vm| vm[:name].nil? }

                if vms.empty?
                    raise OperationError,
                          "Blueprint '#{blueprint_name}' has no VMs in its resource group(s)"
                end

                vms
            end
        end

        # Just the names, in the same order.
        #
        # @return [Array<String>]
        def blueprint_vm_names(blueprint_name)
            blueprint_vms(blueprint_name).map {|vm| vm[:name] }
        end

        # Every blueprint on the appliance with the resource groups and VMs it
        # covers, for choosing which one to run.
        #
        # @return [Array<Hash>] :name, :id, :resource_groups, :vms
        def blueprint_summaries
            api_session do |sid|
                by_id = api_list(sid, SETUP_PORT, PATH_RESOURCE_GROUPS)
                        .each_with_object({}) {|rg, acc| acc[rg['_id']] = rg }

                api_list(sid, SETUP_PORT, PATH_BLUEPRINTS).map do |bp|
                    groups = Array(bp['protectionGroups']).map {|rg| by_id[rg['_id']] }.compact

                    {
                        :name            => bp['name'],
                        :id              => bp['_id'],
                        :resource_groups => groups.map {|rg| rg['name'] }.compact,
                        :vms             => groups.flat_map do |rg|
                            Array(rg['vms']).map {|vm| vm['name'] }
                        end.compact
                    }
                end
            end
        end

        # ------------------------------------------------------------------ #
        # Building a blueprint                                                #
        # ------------------------------------------------------------------ #

        # The source site of the vCenter OneSwap reads VMs from, and the KVM
        # target site on the same ONTAP. Read only: see #ensure_conversion_sites
        # to create them.
        #
        # @param vcenter [String] the vCenter host, as given to --vcenter; it
        #   matches the endpoint the source site was registered with by name
        #   or by address
        # @return [Hash] :source_site, :source_virt_env, :source_name,
        #   :target_site, :target_virt_env, :target_name
        def conversion_sites(vcenter)
            api_session do |sid|
                sites = load_sites(sid)
                source, source_env = find_source_site(sites, vcenter)
                raise OperationError, missing_source_message(sites, vcenter) unless source

                target = find_target_site(sites, source)
                raise OperationError, missing_target_message(sites, source) unless target

                site_ids(source, source_env, target)
            end
        end

        # #conversion_sites, creating whichever site is missing. Sites that
        # exist are used as they are, so this is safe to run every time.
        #
        # @param vcenter [Hash] :endpoint, :user, :password -- the vCenter
        #   OneSwap already reads VMs from
        # @param ontap [Hash, nil] :endpoint, :user, :password of the ONTAP
        #   behind the datastores; without it, a missing site is an error
        # @return [Hash] as #conversion_sites
        def ensure_conversion_sites(vcenter, ontap = nil)
            api_session do |sid|
                sites = load_sites(sid)
                source, source_env = find_source_site(sites, vcenter[:endpoint])

                unless source
                    unless ontap
                        raise OperationError,
                              "#{missing_source_message(sites, vcenter[:endpoint])} #{CREATE_SITES_HINT}"
                    end

                    create_site(sid, source_site_payload(vcenter, ontap))
                    sites = load_sites(sid)
                    source, source_env = find_source_site(sites, vcenter[:endpoint])
                    raise OperationError, missing_source_message(sites, vcenter[:endpoint]) unless source
                end

                target = find_target_site(sites, source)

                unless target
                    unless ontap
                        raise OperationError, "#{missing_target_message(sites, source)} #{CREATE_SITES_HINT}"
                    end

                    # Created on another ONTAP, it would never match, and be
                    # created again on every run.
                    unless storage_endpoints(source).any? {|e| same_host?(e, ontap[:endpoint]) }
                        raise OperationError,
                              "--shift-ontap #{ontap[:endpoint]} is not the ONTAP of source site " \
                              "'#{source['name']}' (#{storage_endpoints(source).join(', ')}); " \
                              'pass that one to create its KVM target site.'
                    end

                    create_site(sid, target_site_payload(ontap))
                    target = find_target_site(load_sites(sid), source)
                    raise OperationError, missing_target_message(sites, source) unless target
                end

                site_ids(source, source_env, target)
            end
        end

        # VMs Shift has discovered at the source site. Each carries
        # 'protected' (already in a resource group) and
        # providerParams.vmDisks[] with each disk's datastoreName.
        #
        # @param sites [Hash] from #conversion_sites
        # @return [Array<Hash>]
        def source_vms(sites)
            api_session do |sid|
                api_list(sid, SETUP_PORT,
                         self.class.path_source_vms(sites[:source_site], sites[:source_virt_env]))
            end
        end

        # The source VMs, for choosing which to convert.
        #
        # @return [Array<Hash>] :name, :state, :disks, :resource_group
        def source_vm_summaries(sites)
            api_session do |sid|
                groups = resource_groups_by_vm(sid)

                source_vms(sites).map do |vm|
                    { :name           => vm['name'],
                      :state          => vm['powerState'],
                      :disks          => Array(vm.dig('providerParams', 'vmDisks')).length,
                      :resource_group => groups[vm['_id']] }
                end
            end
        end

        # Re-read the source vCenter, so that VMs created since Shift last
        # looked show up. Blocks until the discovery finishes.
        #
        # TODO(lab): path and response from the spec only; confirm the POST
        # answers {"_id"} and the steps use the usual 4/5 states.
        #
        # @return [String] the discovery id
        def rediscover_source(sites, timeout: nil)
            timeout  = (timeout || @timeouts[:discovery_timeout]).to_f
            interval = @timeouts[:discovery_poll_interval].to_f

            api_session do |sid|
                started = api_post(sid, SETUP_PORT,
                                   self.class.path_source_discovery(sites[:source_site],
                                                                    sites[:source_virt_env]))
                id = started['_id']

                raise OperationError, 'Shift accepted the discovery but returned no id' if id.nil?

                @logger.info("NetApp Shift: discovering source site '#{sites[:source_name]}' (#{id})")
                deadline = Time.now + timeout

                loop do
                    steps = Array(api_get(sid, SETUP_PORT, self.class.path_discovery_steps(id))['steps'])

                    case classify_steps(steps)
                    when :complete
                        break id
                    when :failed
                        failed = steps.select {|s| s['status'] == STATE_FAILED }
                                      .map {|s| s['description'] }.compact
                        raise OperationError,
                              "Shift discovery of source site '#{sites[:source_name]}' failed" \
                              "#{failed.empty? ? '' : " at: #{failed.join(', ')}"}"
                    end

                    if Time.now >= deadline
                        raise OperationError,
                              "Shift discovery of source site '#{sites[:source_name]}' did not " \
                              "finish within #{timeout.round}s"
                    end

                    sleep interval
                end
            end
        end

        # Create a resource group and a blueprint that convert exactly these
        # VMs, so one execution converts them all in parallel. Nothing is
        # deleted afterwards.
        #
        # Shift writes the converted disks to the root of the ONTAP volume
        # behind the VMs' datastore. One OneSwap run imports from one mount,
        # so the VMs must all sit on one datastore.
        #
        # @param name [String] base name: "<name>-rg" and "<name>-bp" are created
        # @param sites [Hash] from #conversion_sites
        # @param vm_names [Array<String>]
        # @param volume [String, nil] ONTAP volume of that datastore. By
        #   default the last component of its NFS path, which is the volume
        #   name when it is mounted at its default junction path.
        # @return [Hash] :blueprint_id, :blueprint_name, :resource_group_id,
        #   :resource_group_name, :datastore, :export
        def create_conversion_blueprint(name, sites, vm_names, volume: nil)
            # Resolved first and on their own sessions: a rediscovery can run
            # for a while.
            vms = resolve_source_vms(sites, vm_names)

            api_session do |sid|
                ensure_unprotected!(sid, vms)
                mapping, export = qtree_mapping(sid, sites, vms, volume)

                rg_name = "#{name}-rg"
                bp_name = "#{name}-bp"

                rg_id = create_resource_group(sid, rg_name, sites, vms, mapping)

                begin
                    bp_id = create_blueprint(sid, bp_name, sites, rg_id, vms)
                rescue Error => e
                    # The group now holds the VMs, and a VM can only be in one.
                    raise OperationError,
                          "#{e.message}\nResource group '#{rg_name}' was created and holds " \
                          "#{vm_names.join(', ')}; delete it in the Shift UI before retrying."
                end

                { :blueprint_id        => bp_id,
                  :blueprint_name      => bp_name,
                  :resource_group_id   => rg_id,
                  :resource_group_name => rg_name,
                  :datastore           => mapping.first['datastoreName'],
                  :export              => export }
            end
        end

        # Whether a blueprint has already run, is running, or failed -- nil if
        # it has never run or the appliance does not list it.
        #
        # Read from the blueprint's lastExecution, which carries a numeric
        # status and the execution type:
        #
        #   {"drPlan" => {"_id" => .., "name" => ..},
        #    "lastExecution" => {"_id" => .., "status" => 4, "type" => "convert"}}
        #
        # (NetApp's own client read a "recoveryStatus" string off drPlan
        # instead; appliances in the field do not return that field.)
        #
        # Still only an optimisation -- it saves a pointless compliance check
        # and trigger. The reliable signal that a blueprint cannot run again
        # is the AlreadyExecuted raised by #trigger_conversion.
        #
        # @return [Hash, nil] :status, :type, :execution_id, :complete, :failed, :running
        def blueprint_execution_state(blueprint_name)
            api_session do |sid|
                id       = find_blueprint(sid, blueprint_name)['_id']
                response = api_get(sid, RECOVERY_PORT, PATH_BLUEPRINT_STATUS)

                @logger.debug("NetApp Shift: drplan/status -> #{response.inspect}")

                entries = response.is_a?(Hash) ? Array(response['list']) : Array(response)
                entry   = entries.find do |e|
                    e.is_a?(Hash) && e.dig('drPlan', '_id') == id
                end

                if entry.nil?
                    @logger.debug("NetApp Shift: blueprint #{id} absent from drplan/status")
                    next nil
                end

                last = entry['lastExecution']

                if last.nil?
                    @logger.debug("NetApp Shift: blueprint #{id} has no lastExecution")
                    next nil
                end

                status = last['status']

                {
                    :status       => status,
                    :type         => last['type'],
                    :execution_id => last['_id'],
                    :complete     => status == STATE_SUCCESS,
                    :failed       => status == STATE_FAILED,
                    :running      => ![STATE_SUCCESS, STATE_FAILED].include?(status)
                }
            end
        end

        # Job steps of an execution. Each carries a 'description' and a
        # 'status' (see STATE_SUCCESS / STATE_FAILED).
        #
        # @return [Array<Hash>]
        def job_steps(execution_id)
            api_session do |sid|
                response = api_get(sid, RECOVERY_PORT,
                                   self.class.path_execution_steps(execution_id))

                Array(response['steps'])
            end
        end

        # Overall state of an execution, derived from its job steps. This is
        # keyed by execution id rather than blueprint, so unlike
        # #blueprint_execution_state it does not depend on the blueprint being
        # listed anywhere.
        #
        # @return [Symbol] :complete, :failed, :running or :unknown
        def execution_status(execution_id)
            classify_steps(job_steps(execution_id))
        end

        # Paths of the converted disks for a VM on the locally mounted source
        # NFS datastore, in disk order.
        #
        # Observed Shift naming (verified on hardware, single and multi-disk):
        # the first disk is "<vm-name>.qcow2" and each additional disk is
        # "<vm-name>_<n>.qcow2", all in the datastore root next to the VM's
        # folder. Disk order is assumed to follow the source device order.
        #
        # @param count [Integer] number of disks the VM has
        # @return [Array<String>] existing paths, first disk first
        # @raise [Error] naming every expected file that is missing
        def converted_disks(vm_name, mount, count)
            if count.to_i < 1
                raise ArgumentError, 'converted_disks requires a positive disk count'
            end

            expected = [File.join(mount.to_s, "#{vm_name}.qcow2")]
            (1...count.to_i).each do |i|
                expected << File.join(mount.to_s, "#{vm_name}_#{i}.qcow2")
            end

            missing = expected.reject {|path| File.file?(path) }

            unless missing.empty?
                raise Error,
                      "Converted disk(s) not found for '#{vm_name}': #{missing.join(', ')}. " \
                      'Verify the mount point and that the blueprint execution completed.'
            end

            expected
        end

        # ------------------------------------------------------------------ #
        # Actions                                                             #
        # ------------------------------------------------------------------ #

        # Request a compliance check for a blueprint and poll until it
        # succeeds.
        #
        # @return [Hash] :task_id and the appliance's :result payload
        # @raise [OperationError] if it fails or never settles
        def run_compliance_check(blueprint_name, settle: nil)
            settle = settle.nil? ? @timeouts[:compliance_settle].to_i : settle.to_i

            # A blueprint needs a moment to settle before it will pass a check.
            # Matches NetApp's own client; done before opening a session so one
            # is not held idle.
            if settle > 0
                @logger.info("NetApp Shift: letting blueprint '#{blueprint_name}' " \
                             "settle for #{settle}s before the compliance check")
                sleep settle
            end

            api_session do |sid|
                id = find_blueprint(sid, blueprint_name)['_id']

                started = api_post(sid, SETUP_PORT,
                                   self.class.path_compliance_request(id),
                                   :timeout => @timeouts[:compliance_timeout])

                task_id = started['taskId']

                if task_id.nil?
                    raise OperationError,
                          "Compliance check for '#{blueprint_name}' returned no task id"
                end

                @logger.info("NetApp Shift: compliance check task #{task_id}")

                poll_compliance(sid, task_id, blueprint_name)
            end
        end

        # Execute a blueprint. With CONVERSION this converts the disks only;
        # no VM is built on the target hypervisor.
        #
        # @param ignore_powered_on [Boolean] convert from a point-in-time
        #   snapshot even if VMs in the blueprint are running. This is the
        #   override behind the Shift UI's "Continue" prompt; the resulting
        #   image is crash-consistent, not quiesced.
        # @return [String] the execution id
        # @raise [AlreadyExecuted] if the blueprint has already converted
        # @raise [PoweredOnVms] if VMs are running and the override is off
        def trigger_conversion(blueprint_name, ignore_powered_on: false)
            api_session do |sid|
                id = find_blueprint(sid, blueprint_name)['_id']

                payload = {
                    'serviceAccounts' => {
                        'common' => { 'loginId' => nil, 'password' => nil },
                        'vms'    => []
                    }
                }

                # Only added when asked for, so the default request stays
                # byte-identical to the one already known to work.
                payload['ignorePoweredOnVms'] = true if ignore_powered_on

                response = api_post(sid, RECOVERY_PORT,
                                    self.class.path_execution(id, CONVERSION),
                                    :body => payload)

                execution_id = response['_id'] || deep_find(response, '_id')

                if execution_id.nil?
                    raise OperationError,
                          "Shift accepted the execution of '#{blueprint_name}' but " \
                          'returned no execution id'
                end

                execution_id
            end
        end

        # Block until an execution reaches a terminal state.
        #
        # Completion is read from the execution's own job steps, so this works
        # regardless of whether the blueprint shows up in the appliance's
        # blueprint status list. A fresh session is opened per poll so a long
        # conversion cannot outlive its session.
        #
        # @param timeout [Integer, nil] overall ceiling in seconds; nil or 0
        #   waits indefinitely (the caller decides how to surface Ctrl+C)
        # @return [Hash] :status and the final :steps
        def wait_for_completion(blueprint_name, execution_id, timeout: nil, interval: nil)
            interval = (interval || @timeouts[:status_poll_interval]).to_f
            deadline = Time.now + timeout.to_f if timeout && timeout.to_f > 0
            t0       = Time.now

            loop do
                steps = job_steps(execution_id)

                case classify_steps(steps)
                when :complete
                    return { :status => 'complete', :steps => steps }
                when :failed
                    failed = steps.select {|s| s['status'] == STATE_FAILED }
                                  .map {|s| s['description'] }.compact
                    raise OperationError,
                          "Shift execution #{execution_id} of '#{blueprint_name}' failed" \
                          "#{failed.empty? ? '' : " at: #{failed.join(', ')}"}"
                end

                waited = (Time.now - t0).round
                @logger.info("NetApp Shift: execution #{execution_id} still running " \
                             "after #{waited}s")

                if deadline && Time.now >= deadline
                    raise OperationError,
                          "Timed out after #{waited}s waiting for execution #{execution_id} " \
                          "of blueprint '#{blueprint_name}'"
                end

                sleep interval
            end
        end

        private

        # Every step succeeded / any step failed / still working / no steps yet.
        def classify_steps(steps)
            return :unknown if steps.empty?

            statuses = steps.map {|s| s['status'] }

            return :failed   if statuses.include?(STATE_FAILED)
            return :complete if statuses.all? {|s| s == STATE_SUCCESS }

            :running
        end

        def poll_compliance(session_id, task_id, blueprint_name)
            limit    = @timeouts[:compliance_poll_limit].to_i
            interval = @timeouts[:compliance_poll_interval].to_f

            limit.times do
                response = api_post(session_id, SETUP_PORT,
                                    self.class.path_compliance_status(task_id),
                                    :timeout => @timeouts[:compliance_timeout])

                status = response['status'].to_s

                if status == 'succeeded'
                    # The result carries the appliance's per-check findings.
                    # Logged rather than discarded so a check that "passed"
                    # but flagged something is still visible.
                    @logger.debug("NetApp Shift: compliance result -> #{response['result'].inspect}")

                    return { :task_id => task_id, :result => response['result'] }
                end

                if ['failed', 'error'].include?(status)
                    raise OperationError,
                          "Compliance check for '#{blueprint_name}' #{status}: " \
                          "#{response['result'].inspect}"
                end

                @logger.debug("NetApp Shift: compliance #{task_id} is #{status}")
                sleep interval
            end

            raise OperationError,
                  "Compliance check for '#{blueprint_name}' did not finish within " \
                  "#{(limit * interval).round}s"
        end

        # By id or by name. Names are not unique on the appliance, so the
        # blueprints OneSwap creates are referred to by id.
        def find_blueprint(session_id, blueprint_name)
            all       = api_list(session_id, SETUP_PORT, PATH_BLUEPRINTS)
            blueprint = all.find {|bp| bp['_id'] == blueprint_name } ||
                        all.find {|bp| bp['name'] == blueprint_name }

            if blueprint.nil?
                known = all.map {|bp| bp['name'] }.compact
                raise OperationError,
                      "Blueprint '#{blueprint_name}' not found on #{@server}. " \
                      "Available blueprints: #{known.empty? ? '(none)' : known.join(', ')}"
            end

            blueprint
        end

        CREATE_SITES_HINT = 'Create it in the Shift UI, or pass --shift-ontap, --shift-ontap-user ' \
                            'and --shift-ontap-pass to let OneSwap create it.'.freeze

        # Every site, in detail: only the detail carries the environments.
        def load_sites(session_id)
            api_list(session_id, SETUP_PORT, PATH_SITES).map do |site|
                api_get(session_id, SETUP_PORT, self.class.path_site(site['_id']))
            end
        end

        def site_ids(source, source_env, target)
            { :source_site     => source['_id'],
              :source_virt_env => source_env['_id'],
              :source_name     => source['name'],
              :target_site     => target['_id'],
              :target_virt_env => target['virtualizationEnvironments'].first['_id'],
              :target_name     => target['name'] }
        end

        # The vmware source site with a vCenter at this endpoint, and that
        # vCenter's environment in it; nil if there is none.
        def find_source_site(sites, vcenter)
            matches = sites.filter_map do |site|
                next unless site['hypervisor'] == 'vmware' && site_purpose(site) == 'source'

                env = Array(site['virtualizationEnvironments']).find do |ve|
                    same_host?(ve.dig('credentials', 'endPoint'), vcenter)
                end
                [site, env] if env
            end

            if matches.length > 1
                raise OperationError,
                      "Several Shift source sites have vCenter #{vcenter}: " \
                      "#{matches.map {|site, _| site['name'] }.join(', ')}. Remove the extra ones."
            end

            matches.first
        end

        # The KVM target site using the same ONTAP as the source site; nil if
        # there is none. Shift converts on the source volume, so the target
        # has nothing else to offer: its KVM environment has no endpoint or
        # credentials.
        def find_target_site(sites, source)
            ontap   = storage_endpoints(source)
            matches = sites.select do |site|
                site['hypervisor'] == 'kvm' && site_purpose(site) == 'target' &&
                    !Array(site['virtualizationEnvironments']).empty? &&
                    storage_endpoints(site).any? {|e| ontap.any? {|o| same_host?(e, o) } }
            end

            if matches.length > 1
                raise OperationError,
                      "Several KVM target sites use the ONTAP of source site '#{source['name']}': " \
                      "#{matches.map {|site| site['name'] }.join(', ')}. Remove the extra ones."
            end

            matches.first
        end

        def missing_source_message(sites, vcenter)
            "No Shift source site has vCenter #{vcenter}. Source sites: " \
                "#{describe_sites(sites, 'source')}."
        end

        def missing_target_message(sites, source)
            'No Shift target site with hypervisor KVM uses the ONTAP of source site ' \
                "'#{source['name']}' (#{storage_endpoints(source).join(', ')}). " \
                "Target sites: #{describe_sites(sites, 'target')}."
        end

        # As NetApp's client creates a source site. Shift checks the vCenter
        # and ONTAP certificates only with :verify_tls; otherwise it accepts
        # self-signed ones, as on the sites the Shift UI created.
        #
        # TODO(lab): with verification on, which trust store Shift checks
        # against (it runs on Node.js on Windows, which may not use the
        # Windows store).
        def source_site_payload(vcenter, ontap)
            { 'name'                       => "oneswap-vcenter-#{vcenter[:endpoint]}",
              'connectorId'                => connector_id,
              'sitePurpose'                => { '_id' => '1' },
              'location'                   => { '_id' => '1' },
              'virtualizationEnvironments' => [{
                  'provider'    => { '_id' => '1' },
                  'version'     => '7',
                  'credentials' => { 'endPoint'          => vcenter[:endpoint],
                                     'loginId'           => vcenter[:user],
                                     'password'          => vcenter[:password],
                                     'skipSSLValidation' => !@verify_tls }
              }],
              'storageEnvironments'        => [ontap_environment(ontap)],
              'sddcEnvironments'           => [],
              'storageType'                => 'ontap_nfs',
              'hypervisor'                 => 'vmware' }
        end

        # NetApp's client only creates Hyper-V targets. This is its payload
        # with the KVM environment the UI created: provider 4, version "7",
        # and an empty endpoint.
        #
        # TODO(lab): not yet sent to an appliance.
        def target_site_payload(ontap)
            { 'name'                       => "oneswap-kvm-#{ontap[:endpoint]}",
              'connectorId'                => connector_id,
              'sitePurpose'                => { '_id' => '2' },
              'location'                   => { '_id' => '1' },
              'virtualizationEnvironments' => [{
                  'provider'    => { '_id' => '4' },
                  'version'     => '7',
                  'credentials' => { 'endPoint' => '' }
              }],
              'storageEnvironments'        => [ontap_environment(ontap)],
              'sddcEnvironments'           => [],
              'storageType'                => 'ontap_nfs',
              'hypervisor'                 => 'kvm' }
        end

        def ontap_environment(ontap)
            { 'provider'    => { '_id' => '2' },
              'version'     => '9',
              'credentials' => { 'endPoint'          => ontap[:endpoint],
                                 'loginId'           => ontap[:user],
                                 'password'          => ontap[:password],
                                 'skipSSLValidation' => !@verify_tls } }
        end

        # TODO(lab): whether creating a source site also starts its discovery.
        # If it does not, the first conversion's VM lookup rediscovers it.
        def create_site(session_id, payload)
            response = api_post(session_id, SETUP_PORT, PATH_SITES, :body => payload)

            created_id(session_id, response, PATH_SITES, payload['name'], 'site')
        end

        # From the tenant in the login response. The appliance has a single
        # connector, whose id is the literal "connector_id".
        def connector_id
            return @connector_id if @connector_id

            raise OperationError, 'Shift session: the login response lists no connector'
        end

        def site_purpose(site)
            site.dig('sitePurpose', 'key')
        end

        # Whether two endpoints are the same host, by name or by address: a
        # site registered by IP address must still match a vCenter given by
        # name, or OneSwap would create a second site for it.
        def same_host?(a, b)
            a = a.to_s.strip.downcase
            b = b.to_s.strip.downcase
            return false if a.empty? || b.empty?
            return true if a == b

            !(host_addresses(a) & host_addresses(b)).empty?
        end

        def host_addresses(host)
            @host_addresses ||= {}
            @host_addresses[host] ||= Addrinfo.getaddrinfo(host, nil).map(&:ip_address).uniq
        rescue SocketError
            @host_addresses[host] = []
        end

        def storage_endpoints(site)
            Array(site['storageEnvironments']).map do |se|
                se.dig('credentials', 'endPoint').to_s.strip.downcase
            end.reject(&:empty?)
        end

        # "name (endpoint)" for each site of a purpose, for error messages.
        def describe_sites(sites, purpose)
            list = sites.select {|site| site_purpose(site) == purpose }.map do |site|
                ends = Array(site['virtualizationEnvironments'])
                       .map {|ve| ve.dig('credentials', 'endPoint').to_s }
                       .reject(&:empty?)
                ends.empty? ? site['name'] : "#{site['name']} (#{ends.join(', ')})"
            end

            list.empty? ? '(none)' : list.join(', ')
        end

        # VM id => name of the resource group holding it.
        def resource_groups_by_vm(session_id)
            api_list(session_id, SETUP_PORT, PATH_RESOURCE_GROUPS).each_with_object({}) do |rg, acc|
                Array(rg['vms']).each {|vm| acc[vm['_id']] = rg['name'] }
            end
        end

        # The source VMs by name, in the order asked for. Shift only knows the
        # VMs of its last discovery, so a VM it has not seen triggers one.
        def resolve_source_vms(sites, names)
            vms     = source_vms(sites)
            missing = names - vms.map {|vm| vm['name'] }

            unless missing.empty?
                @logger.info("NetApp Shift: #{missing.join(', ')} not discovered yet")
                rediscover_source(sites)

                vms     = source_vms(sites)
                missing = names - vms.map {|vm| vm['name'] }
            end

            unless missing.empty?
                raise OperationError,
                      "Shift does not see #{missing.join(', ')} at source site " \
                      "'#{sites[:source_name]}', even after rediscovering it."
            end

            by_name    = vms.group_by {|vm| vm['name'] }
            duplicates = names.select {|n| by_name[n].length > 1 }

            unless duplicates.empty?
                raise OperationError,
                      "Several VMs at source site '#{sites[:source_name]}' are named " \
                      "#{duplicates.join(', ')}; rename them in vCenter to convert them."
            end

            names.map {|n| by_name[n].first }
        end

        # A VM can be in one resource group only.
        def ensure_unprotected!(session_id, vms)
            held = vms.select {|vm| vm['protected'] }
            return if held.empty?

            groups = api_list(session_id, SETUP_PORT, PATH_RESOURCE_GROUPS)
            plans  = api_list(session_id, SETUP_PORT, PATH_BLUEPRINTS)

            list = held.map do |vm|
                group = groups.find {|rg| Array(rg['vms']).any? {|v| v['_id'] == vm['_id'] } }
                next vm['name'] unless group

                # The blueprints of that group are what --shift-blueprint takes,
                # such as the one an earlier run created for this batch.
                bps = plans.select do |bp|
                    Array(bp['protectionGroups']).any? {|rg| rg['_id'] == group['_id'] }
                end.map {|bp| "'#{bp['name']}' (#{bp['_id']})" }

                "#{vm['name']} (resource group '#{group['name']}'" \
                    "#{bps.empty? ? '' : ", blueprint #{bps.join(', ')}"})"
            end

            raise OperationError,
                  "Already in a Shift resource group: #{list.join(', ')}. A VM can only be in " \
                  'one: convert it with --shift-blueprint and that group\'s blueprint, or delete ' \
                  'the group in the Shift UI first.'
        end

        # Where Shift writes the converted disks: the root of the ONTAP volume
        # behind the VMs' datastore.
        #
        # @return [Array] the datastoreQtreeMapping, and the NFS export
        #   ("host:/path") the disks will be on
        def qtree_mapping(session_id, sites, vms, volume)
            # From the disks rather than the VM's datastores, which also list
            # where a mounted ISO lives.
            names = vms.flat_map do |vm|
                Array(vm.dig('providerParams', 'vmDisks')).map {|d| d['datastoreName'] }
            end.compact.uniq

            if names.empty?
                raise OperationError,
                      "Shift reports no disks for #{vms.map {|vm| vm['name'] }.join(', ')}"
            end

            if names.length > 1
                raise OperationError,
                      "The disks of these VMs are on several datastores (#{names.join(', ')}). " \
                      'Shift writes each datastore\'s disks to its own volume and --shift-mount ' \
                      'covers one, so convert them in batches, one datastore each.'
            end

            resource = api_list(session_id, SETUP_PORT,
                                self.class.path_resources(sites[:source_site], sites[:source_virt_env]))
                       .find {|r| r['resourceType'] == 'datastore' && r['name'] == names.first }
            type     = resource && resource.dig('providerParams', 'type')
            storage  = (resource && resource.dig('providerParams', 'storage')) || {}

            if type != 'NFS' || storage['remotePath'].to_s.empty?
                raise OperationError,
                      "Datastore '#{names.first}' is #{type ? "a #{type} datastore" : 'not known to Shift'}; " \
                      'Shift converts from NFS datastores on ONTAP only.'
            end

            volume = (volume || File.basename(storage['remotePath'])).to_s

            if volume.empty? || volume == '/'
                raise OperationError,
                      "Cannot tell the ONTAP volume of datastore '#{names.first}' from its NFS " \
                      "path #{storage['remotePath']}; pass it with --shift-volume."
            end

            mapping = [{ 'datastoreName' => names.first,
                         'volumeName'    => volume,
                         'volumePath'    => volume,
                         'qtreeName'     => QTREE_CUSTOM }]

            [mapping, "#{storage['remoteHost']}:#{storage['remotePath']}"]
        end

        # Payload as the Shift UI stored it for a conversion group, plus the
        # replication schedule NetApp's client sends (unused by a one-off
        # conversion).
        #
        # TODO(lab): built from what the appliance returns, not from a POST
        # the UI was seen sending. Compare with the UI's request body, in
        # particular the qtree mapping.
        def create_resource_group(session_id, name, sites, vms, mapping)
            ids = vms.map {|vm| { '_id' => vm['_id'] } }

            payload = {
                'name'            => name,
                'sourceSite'      => { '_id' => sites[:source_site] },
                'sourceVirtEnv'   => { '_id' => sites[:source_virt_env] },
                'vms'             => ids,
                'bootOrder'       => { 'vms' => ids.map {|id| { 'vm' => id, 'order' => BOOT_ORDER } } },
                'bootDelay'       => ids.map {|id| { 'vm' => id, 'delaySecs' => 0 } },
                'scripts'         => [],
                'migrationMode'   => MIGRATION_MODE,
                'replicationPlan' => {
                    'targetSite'            => { '_id' => sites[:target_site] },
                    'targetVirtEnv'         => { '_id' => sites[:target_virt_env] },
                    'snapshotType'          => SNAPSHOT_TYPE,
                    'datastoreQtreeMapping' => mapping,
                    'frequencyMins'         => '30',
                    'retryCount'            => 3,
                    'numSnapshotsToRetain'  => 2
                }
            }

            response = api_post(session_id, SETUP_PORT, PATH_RESOURCE_GROUPS, :body => payload)

            created_id(session_id, response, PATH_RESOURCE_GROUPS, name, 'resource group')
        end

        # A convert-only blueprint: no per-VM settings or network mappings,
        # since nothing is built on the target, and no guest credentials.
        #
        # TODO(lab): empty vmSettings is what NetApp's client sends for a
        # conversion; the UI filled them in per VM. Compare with the UI's
        # request body.
        def create_blueprint(session_id, name, sites, resource_group_id, vms)
            ids = vms.map {|vm| { '_id' => vm['_id'] } }

            payload = {
                'name'             => name,
                'sourceSite'       => { '_id' => sites[:source_site] },
                'sourceVirtEnv'    => { '_id' => sites[:source_virt_env] },
                'targetSite'       => { '_id' => sites[:target_site] },
                'targetVirtEnv'    => { '_id' => sites[:target_virt_env] },
                'rpoSeconds'       => 0,
                'rtoSeconds'       => 0,
                'protectionGroups' => [{ '_id' => resource_group_id }],
                'bootOrder'        => {
                    'protectionGroups' => [{ 'protectionGroup' => { '_id' => resource_group_id },
                                             'order'           => BOOT_ORDER }],
                    'vms'              => ids.map {|id| { 'vm' => id, 'order' => BOOT_ORDER } }
                },
                'vmSettings'       => [],
                'mappings'         => [],
                'ipConfig'         => { 'type' => 'do_not_config', 'targetNetworks' => [] },
                'serviceAccounts'  => [],
                # Skips Shift's in-guest preparation (removing VMware Tools and
                # the like), which needs guest credentials. OneSwap prepares
                # the guest itself.
                'overridePrepareVM' => true,
                'targetDiskFormat'  => TARGET_DISK_FORMAT
            }

            response = api_post(session_id, SETUP_PORT, PATH_BLUEPRINTS, :body => payload)

            created_id(session_id, response, PATH_BLUEPRINTS, name, 'blueprint')
        end

        # The id of an object just created. NetApp's client reads '_id' off
        # the response; if it is not there, the object is looked up by its
        # name, which OneSwap makes unique.
        def created_id(session_id, response, path, name, kind)
            id = response.is_a?(Hash) ? response['_id'] : nil
            id ||= api_list(session_id, SETUP_PORT, path).find {|o| o['name'] == name }&.dig('_id')

            raise OperationError, "Shift accepted the #{kind} '#{name}' but returned no id" if id.nil?

            @logger.info("NetApp Shift: created #{kind} '#{name}' (#{id})")
            id
        end

        # Shift's URI is built as "<server>:<port>/api/...", so the value has
        # to carry a scheme and nothing else.
        def normalize_server(server)
            value = server.to_s.strip.sub(%r{/+\z}, '')

            raise ArgumentError, 'Shift :server is required' if value.empty?

            value = "https://#{value}" unless value.match?(%r{\A\w+://})

            if value.match?(%r{\A\w+://[^/]+:\d+\z})
                raise ArgumentError,
                      "Shift :server must not include a port (#{value}); the service " \
                      'port is chosen per request'
            end

            value
        end

        # ---------------------------- transport --------------------------- #

        # Open a session, yield its id, end the session. Re-entrant: nested
        # calls reuse the open session rather than opening another.
        def api_session
            return yield(@session_id) if @session_id

            response = api_request(Net::HTTP::Post, SESSION_PORT, '/api/tenant/session',
                                   :body => { 'loginId' => @username,
                                              'password' => @password })

            sid = response.dig('session', '_id') || deep_find(response, '_id')

            raise OperationError, 'Shift session: no session id in response' if sid.nil?

            @session_id   = sid
            @connector_id = Array(response.dig('tenant', 'connectors')).first&.dig('_id')

            begin
                yield sid
            ensure
                @session_id = nil
                begin
                    api_request(Net::HTTP::Post, SESSION_PORT, '/api/tenant/session/end',
                                :body => { 'sessionId' => sid }, :session => sid)
                rescue StandardError => e
                    @logger.warn("NetApp Shift: could not end session: #{e.message}")
                end
            end
        end

        def api_get(session_id, port, path, timeout: nil)
            api_request(Net::HTTP::Get, port, path,
                        :session => session_id, :timeout => timeout)
        end

        def api_post(session_id, port, path, body: nil, timeout: nil)
            api_request(Net::HTTP::Post, port, path,
                        :session => session_id, :body => body, :timeout => timeout)
        end

        # GET a paged setup collection and return its 'list'. The appliance
        # has returned whole collections so far (30 VMs in one page); the page
        # size is not documented, so a short page is reported, not followed.
        def api_list(session_id, port, path)
            response = api_get(session_id, port, path)
            list     = Array(response['list'])
            total    = response['totalCount']

            if total.is_a?(Integer) && total > list.length
                @logger.warn("NetApp Shift: #{path} returned #{list.length} of #{total} entries")
            end

            list
        end

        # Shift appliances ship self-signed certificates, so by default they
        # are accepted, as NetApp's own client does. With :verify_tls the
        # certificate is checked against the system trust store, which also
        # honours SSL_CERT_FILE and SSL_CERT_DIR.
        def tls_verify_mode
            @verify_tls ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE
        end

        # One JSON request.
        def api_request(method_class, port, path, body: nil, session: nil, timeout: nil)
            timeout = (timeout || @timeouts[:http_timeout]).to_i
            uri     = URI.parse("#{@server}:#{port}#{path}")
            http    = Net::HTTP.new(uri.host, uri.port)

            http.use_ssl      = uri.scheme == 'https'
            http.verify_mode  = tls_verify_mode if http.use_ssl?
            http.open_timeout = timeout
            http.read_timeout = timeout

            request = method_class.new(uri.request_uri)
            request['Content-Type'] = 'application/json'
            request['netapp-sie-sessionid'] = session if session
            request.body = JSON.generate(body) if body

            @logger.debug("NetApp Shift: #{method_class::METHOD} #{uri}")

            response = http.request(request)

            raise_api_error(response, path) unless response.is_a?(Net::HTTPSuccess)

            response.body.to_s.empty? ? {} : JSON.parse(response.body)
        rescue JSON::ParserError => e
            raise OperationError, "Shift API #{path} returned invalid JSON: #{e.message}"
        rescue OpenSSL::SSL::SSLError => e
            hint = if @verify_tls
                       ' Add the CA that signed the Shift certificate to the system trust store, ' \
                           'or leave out --shift-verify-cert to accept self-signed certificates.'
                   end
            raise OperationError, "Shift API #{path} failed: #{e.class}: #{e.message}.#{hint}"
        rescue SystemCallError, Net::OpenTimeout, Net::ReadTimeout => e
            raise OperationError, "Shift API #{path} failed: #{e.class}: #{e.message}"
        end

        # Turn an error response into the most useful exception available.
        # The appliance answers with
        #   {"level":"error","message":"...","errors":[{"code":"...","message":"..."}]}
        # so the readable message is pulled out rather than dumping the blob.
        def raise_api_error(response, path)
            parsed = begin
                JSON.parse(response.body.to_s)
            rescue JSON::ParserError
                nil
            end

            # The appliance's top-level "message" is often the literal string
            # "[object Object]", so the first entry of "errors" is the one
            # worth reading. Later entries carry structured detail instead.
            errors  = parsed.is_a?(Hash) ? Array(parsed['errors']).select {|e| e.is_a?(Hash) } : []
            detail  = errors.first || (parsed.is_a?(Hash) ? parsed : nil)
            code    = detail.is_a?(Hash) ? detail['code'] : nil
            message = (detail.is_a?(Hash) && detail['message']) ||
                      response.body.to_s[0, 300]

            if code == ERR_ALREADY_EXECUTED || message.to_s.match?(/No further execution is allowed/i)
                raise AlreadyExecuted.new(message.to_s,
                                          :code => code,
                                          :http_status => response.code.to_i)
            end

            if code == ERR_VMS_POWERED_ON
                raise PoweredOnVms.new(
                    message.to_s,
                    :code        => code,
                    :http_status => response.code.to_i,
                    :vm_names    => errors.flat_map {|e| Array(e['poweredOnVmNames']) }.compact.uniq
                )
            end

            raise OperationError.new(
                "Shift API #{path} returned #{response.code}: #{message}",
                :code => code, :http_status => response.code.to_i
            )
        end

        # First value for key anywhere in a nested structure; the session
        # response nests the id.
        def deep_find(obj, key)
            case obj
            when Hash
                return obj[key] if obj.key?(key)

                obj.each_value do |v|
                    found = deep_find(v, key)
                    return found unless found.nil?
                end
                nil
            when Array
                obj.each do |item|
                    found = deep_find(item, key)
                    return found unless found.nil?
                end
                nil
            end
        end

    end

end
