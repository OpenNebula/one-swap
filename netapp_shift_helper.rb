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
# OneSwap looks up the source site (vCenter + ONTAP) and the KVM target site,
# and creates them if they're missing and we have ONTAP credentials
# (#ensure_conversion_sites). For each batch it either runs a blueprint made in
# the Shift UI, or creates a resource group and blueprint for just the VMs
# being converted (#create_conversion_blueprint). Nothing gets deleted, the
# converted disks and Shift's objects stay until someone removes them in the UI.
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

    # Shift won't execute a blueprint that already converted successfully, or
    # whose VMs were all converted before. We treat that as fine since the
    # disks are already on the datastore. Clearing old executions is done in
    # the Shift UI (or with NetApp's removeBpJobs.ps1), OneSwap doesn't do it.
    class AlreadyExecuted < OperationError; end

    # There's no source site for the vCenter, or no KVM target site for it.
    # OneSwap can create both if it has the ONTAP credentials.
    class MissingSite < OperationError; end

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

        MONITORING_PORT = 3697
        SESSION_PORT    = 3698
        SETUP_PORT      = 3700
        RECOVERY_PORT   = 3704

        # The only execution type OneSwap uses. Shift also offers "migrate",
        # which builds a VM on the destination hypervisor -- not possible here,
        # because the destination is a qcow2 on an NFS export rather than a
        # hypervisor Shift can drive.
        CONVERSION = 'convert'.freeze

        # States of job steps and executions. A step goes 1, 2, 3 (running on
        # a worker), then 4 or 5, as seen in its statusLog.
        STATE_RUNNING = 3
        STATE_SUCCESS = 4
        STATE_FAILED  = 5

        # How long to wait for converted disks to appear on the mount after
        # a conversion, and how often to look (#converted_disks).
        DISK_WAIT          = 300
        DISK_WAIT_INTERVAL = 5

        # API paths. Collected here because the appliance is inconsistent
        # about casing -- the status collection is "drplan", the per-plan
        # execution path is "drPlan". Both are verified against a live
        # appliance; neither is a typo to be "corrected".
        PATH_SITES            = '/api/setup/site'.freeze
        PATH_BLUEPRINTS       = '/api/setup/drplan'.freeze
        PATH_RESOURCE_GROUPS  = '/api/setup/protectionGroup'.freeze
        PATH_BLUEPRINT_STATUS = '/api/recovery/drplan/status'.freeze
        PATH_EXECUTIONS       = '/api/recovery/execution'.freeze
        PATH_VMS              = '/api/setup/vm'.freeze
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

        def self.path_compliance_check(blueprint_id)
            "/api/setup/compliance/bluePrint/#{blueprint_id}/checkrequest"
        end

        def self.path_compliance_status(blueprint_id)
            "/api/setup/compliance/bluePrint/#{blueprint_id}/finalstatus"
        end

        def self.path_compliance_results(blueprint_id)
            "/api/setup/compliance/bluePrint/#{blueprint_id}/results"
        end

        # bluePrint, not the old drPlan path. Shift still answers on
        # /drPlan/, but passes the id on as drPlanId, the partial workflow
        # check then finds no VMs and fails with ERSCSTEX019 ("all vms are
        # already successful"). Seen in Shift's recovery log, where the UI's
        # working request comes in with bluePrintId.
        def self.path_execution(blueprint_id, mode)
            "/api/recovery/bluePrint/#{blueprint_id}/#{mode}/execution"
        end

        # Same query Shift's own code sends, seen in its recovery log.
        def self.path_blueprint_executions(blueprint_id)
            "#{PATH_EXECUTIONS}?filter=#{URI.encode_www_form_component(JSON.generate('drPlan._id' => blueprint_id))}"
        end

        def self.path_execution_steps(execution_id)
            "/api/recovery/execution/#{execution_id}/steps"
        end

        # What NetApp's removeBpJobs.ps1 calls. excludeFlag=false leaves out
        # prepare-VM jobs, and our blueprints don't have any.
        def self.path_delete_executions(blueprint_id)
            "/api/recovery/execution/deleteExecution?drPlanId=#{blueprint_id}&excludeFlag=false"
        end

        # Returned when a blueprint has already been executed successfully.
        ERR_ALREADY_EXECUTED = 'ERSCSTEX009'.freeze

        # Returned when every VM in the blueprint was already converted by an
        # earlier execution of the same blueprint (Shift looks them up by its
        # drPlan._id). Handled like ERR_ALREADY_EXECUTED since the disks are
        # already there. A new blueprint for the same VMs converts them again.
        ERR_ALREADY_CONVERTED = 'ERSCSTEX019'.freeze

        # Returned when a VM in the blueprint is still running. Overridable
        # with the ignorePoweredOnVms flag, which is what the Shift UI sends
        # when its "Continue" prompt is accepted.
        ERR_VMS_POWERED_ON = 'ERSCSTEX022'.freeze

        # Settings for the resource groups and blueprints we create. Copied
        # from a conversion plan made in the Shift UI and read back from the
        # API, so they match what the UI stores.
        MIGRATION_MODE     = 'clone_based_conversion'.freeze
        SNAPSHOT_TYPE      = 'clone'.freeze
        TARGET_DISK_FORMAT = 'qcow'.freeze
        # "Custom" in the UI's qtree picker. With the volume name as the path
        # it means the volume root, which is where Shift writes <vm>.qcow2.
        QTREE_CUSTOM       = 'custom'.freeze
        # The UI's default boot order. Nothing gets booted for a conversion,
        # it just has to be a value Shift accepts.
        BOOT_ORDER         = 3

        DEFAULTS = {
            # Per-request socket timeouts.
            :http_timeout             => 30,
            # The compliance check answers once all its checks have run.
            :compliance_timeout       => 300,
            # A freshly created blueprint needs a moment before it will pass a
            # compliance check.
            :compliance_settle        => 20,
            # How often to re-check a running execution.
            :status_poll_interval     => 3,
            # Rediscovering the source vCenter when Shift doesn't know a
            # requested VM yet.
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
        # @option options :notify   [#call] gets the messages the user should
        #   see (sites created, rediscovery, progress). Logged at INFO if not
        #   given.
        # @option options :verify_tls [Boolean] verify the appliance's
        #   certificate, and make the sites we create verify vCenter's and
        #   ONTAP's. Self-signed certificates are accepted by default.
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
            @notify     = options[:notify]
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

        # Finds the source site for our vCenter and the KVM target site on the
        # same ONTAP. Doesn't create anything, see #ensure_conversion_sites
        # for that.
        #
        # @param vcenter [String] the --vcenter host. Matched against the
        #   source site's endpoint by name or IP.
        # @return [Hash] :source_site, :source_virt_env, :source_name,
        #   :target_site, :target_virt_env, :target_name
        def conversion_sites(vcenter)
            api_session do |sid|
                sites = load_sites(sid)
                source, source_env = find_source_site(sites, vcenter)
                raise MissingSite, missing_source_message(sites, vcenter) unless source

                target = find_target_site(sites, source)
                raise MissingSite, missing_target_message(sites, source) unless target

                site_ids(source, source_env, target)
            end
        end

        # Just the source site, which is all we need to list its VMs.
        #
        # @return [Hash] same as #conversion_sites, but the :target_* keys are
        #   nil if there's no KVM target site yet
        # @raise [MissingSite] when there is no source site
        def source_site(vcenter)
            api_session do |sid|
                sites = load_sites(sid)
                source, source_env = find_source_site(sites, vcenter)
                raise MissingSite, missing_source_message(sites, vcenter) unless source

                site_ids(source, source_env, find_target_site(sites, source))
            end
        end

        # Like #conversion_sites, but creates any site that's missing. Existing
        # sites are left alone, so it's safe to call on every run.
        #
        # @param vcenter [Hash] :endpoint, :user, :password of the vCenter we
        #   read VMs from
        # @param ontap [Hash, nil] :endpoint, :user, :password of the ONTAP
        #   behind the datastores. Without it a missing site is an error.
        # @return [Hash] as #conversion_sites
        def ensure_conversion_sites(vcenter, ontap = nil)
            api_session do |sid|
                sites = load_sites(sid)
                source, source_env = find_source_site(sites, vcenter[:endpoint])

                unless source
                    unless ontap
                        raise MissingSite,
                              "#{missing_source_message(sites, vcenter[:endpoint])} #{CREATE_SITES_HINT}"
                    end

                    say("No Shift source site has vCenter #{vcenter[:endpoint]}; creating one...")
                    create_site(sid, source_site_payload(vcenter, ontap))
                    sites = load_sites(sid)
                    source, source_env = find_source_site(sites, vcenter[:endpoint])
                    raise OperationError, missing_source_message(sites, vcenter[:endpoint]) unless source
                end

                target = find_target_site(sites, source)

                unless target
                    unless ontap
                        raise MissingSite, "#{missing_target_message(sites, source)} #{CREATE_SITES_HINT}"
                    end

                    # Shift links the source's ONTAP to the target later on,
                    # so a different ONTAP here means the options are wrong.
                    unless storage_endpoints(source).any? {|e| same_host?(e, ontap[:endpoint]) }
                        raise OperationError,
                              "--shift-ontap #{ontap[:endpoint]} is not the ONTAP of source site " \
                              "'#{source['name']}' (#{storage_endpoints(source).join(', ')}); " \
                              'pass that one to create its KVM target site.'
                    end

                    say("No Shift KVM target site for source site '#{source['name']}'; creating one...")
                    create_site(sid, target_site_payload(ontap))
                    sites  = load_sites(sid)
                    target = find_target_site(sites, source)
                    raise OperationError, missing_target_message(sites, source) unless target
                end

                site_ids(source, source_env, target)
            end
        end

        # VMs Shift has discovered at the source site. Each one has
        # 'protected' (true if it's already in a resource group) and
        # providerParams.vmDisks[] with the datastoreName of each disk.
        #
        # @param sites [Hash] from #conversion_sites
        # @return [Array<Hash>]
        def source_vms(sites)
            api_session do |sid|
                api_list(sid, SETUP_PORT,
                         self.class.path_source_vms(sites[:source_site], sites[:source_virt_env]))
            end
        end

        # The resource group each source VM is in, for the listing. The VM
        # list itself comes from vCenter, so if vCenter has VMs Shift hasn't
        # discovered yet, rediscover first.
        #
        # @param names [Array<String>] the VMs vCenter lists
        # @return [Hash] { VM name => resource group name, or nil if none }.
        #   VMs Shift still doesn't know about are left out.
        def resource_groups(sites, names, rediscover: true)
            vms     = source_vms(sites)
            missing = names - vms.map {|vm| vm['name'] }

            if rediscover && !missing.empty?
                say("Shift has not discovered #{missing.join(', ')} yet; rediscovering source site " \
                    "'#{sites[:source_name]}'...")
                rediscover_source(sites)
                vms = source_vms(sites)
            end

            api_session do |sid|
                groups = resource_groups_by_vm(sid)
                vms.to_h {|vm| [vm['name'], groups[vm['_id']]] }
            end
        end

        # Rediscover the source vCenter so VMs created since Shift last looked
        # show up. Waits for the discovery to finish (about 10s in the lab).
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

                @logger.debug("NetApp Shift: discovery #{id}")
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

        # What #create_conversion_blueprint would find, for --dry-run. Changes
        # nothing on Shift, and doesn't rediscover.
        #
        # @return [Hash] :undiscovered (names Shift doesn't know yet),
        #   :running (names powered on), :held (why some are refused, or nil),
        #   :datastore, :volume, :export, or :storage_error instead of those
        def conversion_plan(sites, vm_names, volume: nil)
            api_session do |sid|
                vms  = source_vms(sites).select {|vm| vm_names.include?(vm['name']) }
                plan = { :undiscovered => vm_names - vms.map {|vm| vm['name'] },
                         :running      => vms.select {|vm| vm['powerState'] == 'POWERED_ON' }.map {|vm| vm['name'] } }

                begin
                    ensure_unprotected!(sid, vms)
                rescue OperationError => e
                    plan[:held] = e.message
                end

                unless vms.empty?
                    begin
                        mapping, export = qtree_mapping(sid, sites, vms, volume)
                        plan.merge!(:datastore => mapping.first['datastoreName'],
                                    :volume    => mapping.first['volumeName'],
                                    :export    => export)
                    rescue OperationError => e
                        plan[:storage_error] = e.message
                    end
                end

                plan
            end
        end

        # Create a resource group and blueprint with just these VMs, so one
        # execution converts them all in parallel. Nothing is cleaned up
        # afterwards.
        #
        # Shift writes the disks to the root of the ONTAP volume behind the
        # VMs' datastore, and we only import from one mount, so all the VMs
        # need to be on the same datastore.
        #
        # @param name [String] base name, creates "<name>-rg" and "<name>-bp"
        # @param sites [Hash] from #conversion_sites
        # @param vm_names [Array<String>]
        # @param volume [String, nil] ONTAP volume of the datastore. Defaults
        #   to the last part of its NFS path, which is the volume name if it's
        #   mounted at the default junction path.
        # @return [Hash] :blueprint_id, :blueprint_name, :resource_group_id,
        #   :resource_group_name, :datastore, :export
        def create_conversion_blueprint(name, sites, vm_names, volume: nil)
            # Done in a separate session since a rediscovery can take a while.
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
                    # The group already holds the VMs, and a VM can only be in
                    # one, so a retry would be refused. Nothing uses it yet.
                    begin
                        api_delete(sid, SETUP_PORT, "#{PATH_RESOURCE_GROUPS}/#{rg_id}")
                    rescue Error => cleanup
                        raise OperationError,
                              "#{e.message}\nResource group '#{rg_name}' was created and holds " \
                              "#{vm_names.join(', ')}, and deleting it failed too (#{cleanup.message}). " \
                              'scripts/shift_reset.rb can remove it.'
                    end

                    raise OperationError,
                          "#{e.message}\nResource group '#{rg_name}' was deleted again, so the " \
                          'same command can be retried.'
                end

                { :blueprint_id        => bp_id,
                  :blueprint_name      => bp_name,
                  :resource_group_id   => rg_id,
                  :resource_group_name => rg_name,
                  :datastore           => mapping.first['datastoreName'],
                  :export              => export }
            end
        end

        # Delete a blueprint and its resource groups, for --shift-cleanup. The
        # executions get cleared first like removeBpJobs.ps1 does, so none are
        # left behind without a blueprint. All three calls work against the
        # appliance.
        def delete_blueprint(blueprint_name)
            api_session do |sid|
                bp = find_blueprint(sid, blueprint_name)

                api_delete(sid, RECOVERY_PORT, self.class.path_delete_executions(bp['_id']))
                api_delete(sid, SETUP_PORT, "#{PATH_BLUEPRINTS}/#{bp['_id']}")
                say("Deleted Shift blueprint '#{bp['name']}' and its executions.")

                Array(bp['protectionGroups']).each do |rg|
                    api_delete(sid, SETUP_PORT, "#{PATH_RESOURCE_GROUPS}/#{rg['_id']}")
                    say("Deleted Shift resource group '#{rg['name'] || rg['_id']}'.")
                end
            end

            nil
        end

        # Everything on the appliance, for scripts/shift_reset.rb.
        #
        # @return [Hash] :sites, :resource_groups, :blueprints, :executions
        def inventory
            api_session do |sid|
                { :sites           => api_list(sid, SETUP_PORT, PATH_SITES),
                  :resource_groups => api_list(sid, SETUP_PORT, PATH_RESOURCE_GROUPS),
                  :blueprints      => api_list(sid, SETUP_PORT, PATH_BLUEPRINTS),
                  :executions      => api_list(sid, RECOVERY_PORT, PATH_EXECUTIONS) }
            end
        end

        # Shift's own log bundle (a zip of all its service logs) for the last
        # hours, for scripts/shift_logs.rb. Shift adds the time window to the
        # key it's given, and answers with the key and download path to use.
        #
        # @return [Array] the zip file name and its content
        def log_bundle(hours)
            api_session do |sid|
                job = api_post(sid, MONITORING_PORT, '/api/monitoring/logs/zip',
                               :body => { 'key'       => "oneswap-#{Time.now.strftime('%Y%m%d-%H%M%S')}",
                                          'lastHours' => hours.to_i })
                key = job['key']
                raise OperationError, "Shift did not start the log zip: #{job.inspect}" unless key

                status = nil
                60.times do
                    status = api_get(sid, MONITORING_PORT, "/api/monitoring/logs/zip/#{key}/status")
                    break unless status['status'] == 'processing'

                    sleep 5
                end

                unless status['status'] == 'completed'
                    raise OperationError, "Shift could not make the log zip: #{status.inspect}"
                end

                download = job['downloadUrl'] || "/api/monitoring/logs/zip/#{key}/download"
                ["#{key}.zip", api_download(sid, MONITORING_PORT, download)]
            end
        end

        # Same call NetApp's Python client makes. Delete the resource groups
        # using the site first.
        def delete_site(site_id)
            api_session {|sid| api_delete(sid, SETUP_PORT, self.class.path_site(site_id)) }
            nil
        end

        def delete_resource_group(resource_group_id)
            api_session {|sid| api_delete(sid, SETUP_PORT, "#{PATH_RESOURCE_GROUPS}/#{resource_group_id}") }
            nil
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

        # The status of an execution (STATE_SUCCESS, STATE_FAILED, or anything
        # else while it runs), nil if Shift doesn't list it. Looked up the way
        # Shift's own code does, by the blueprint's executions.
        def execution_record_status(blueprint_id, execution_id)
            api_session do |sid|
                record = api_list(sid, RECOVERY_PORT, self.class.path_blueprint_executions(blueprint_id))
                         .find {|e| e['_id'] == execution_id }
                record && record['status']&.to_i
            end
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
        # @param wait [Numeric] seconds to wait for them to show up. Right
        #   after Shift reports a conversion done they can be missing for a
        #   bit (lab: seen 3s after "done", absent at first), as the NFS client
        #   caches the directory and "not found" answers for up to a minute.
        # @return [Array<String>] existing paths, first disk first
        # @raise [Error] naming every expected file that is missing
        def converted_disks(vm_name, mount, count, wait: 0)
            if count.to_i < 1
                raise ArgumentError, 'converted_disks requires a positive disk count'
            end

            expected = [File.join(mount.to_s, "#{vm_name}.qcow2")]
            (1...count.to_i).each do |i|
                expected << File.join(mount.to_s, "#{vm_name}_#{i}.qcow2")
            end

            deadline = Time.now + wait.to_f
            missing  = nil
            loop do
                # Listing the directory makes the NFS client look again.
                Dir.children(mount.to_s) if Dir.exist?(mount.to_s)
                missing = expected.reject {|path| File.file?(path) }
                break if missing.empty? || Time.now >= deadline

                say("Waiting for #{missing.map {|p| File.basename(p) }.join(', ')} to show up on #{mount}...") \
                    unless @waiting_for == vm_name
                @waiting_for = vm_name
                sleep DISK_WAIT_INTERVAL
            end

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

        # Run Shift's compliance check of a blueprint and fail on any check
        # that didn't pass, naming it.
        #
        # Shift only queues the check here and answers {"status":"pending"}.
        # Its finalstatus then gets a new timestamp and lastComplianceStatus
        # ("pass", or "partially passed" with a powered-off VM) once done, and
        # results lists every check (lab).
        #
        # @return [Array] the checks that didn't pass but don't block
        #   (POWER_CHECK), as messages
        # @raise [OperationError] naming each failed check
        def run_compliance_check(blueprint_name, settle: nil)
            settle = settle.nil? ? @timeouts[:compliance_settle].to_i : settle.to_i

            # A blueprint needs a moment to settle before it will pass a check.
            # Matches NetApp's own client.
            if settle > 0
                say("Letting the blueprint settle for #{settle}s before the compliance check...")
                sleep settle
            end

            api_session do |sid|
                id     = find_blueprint(sid, blueprint_name)['_id']
                before = compliance_status(sid, id)&.dig('timestamp')

                # The documented call. The old /compliance/drplan/ one ran the
                # checks but stored nothing for the blueprint: its finalstatus
                # answered ESFCOMPRES002 and its results [] (lab).
                api_post(sid, SETUP_PORT, self.class.path_compliance_check(id),
                         :timeout => @timeouts[:compliance_timeout])

                status  = wait_for_compliance(sid, id, before, blueprint_name)
                results = api_get(sid, SETUP_PORT, self.class.path_compliance_results(id))
                @logger.debug("NetApp Shift: compliance #{status} -> #{JSON.generate(results)}")

                failed   = failed_compliance_checks(results)
                blocking = failed.reject {|f| f[:check] == POWER_CHECK }

                unless blocking.empty?
                    raise OperationError,
                          "Shift's compliance check of '#{blueprint_name}' failed:\n  " \
                          "#{blocking.map {|f| f[:text] }.join("\n  ")}"
                end

                if failed.empty? && status != 'pass'
                    raise OperationError, "Shift's compliance check of '#{blueprint_name}' came back '#{status}'"
                end

                failed.map {|f| f[:text] }
            end
        end

        # Fails for powered-off VMs, which Shift converts fine anyway (lab,
        # mixed batch), so it only warns.
        POWER_CHECK = 'check_source_vms_power_state'.freeze

        # The blueprint's last compliance result, nil before its first check
        # (Shift answers ESFCOMPRES002 then).
        def compliance_status(session_id, blueprint_id)
            api_get(session_id, SETUP_PORT, self.class.path_compliance_status(blueprint_id))
        rescue OperationError
            nil
        end

        # Waits for finalstatus to change from what it was before the request:
        # comparing Shift's own timestamps, the two clocks don't matter.
        #
        # @return [String] lastComplianceStatus, e.g. "pass"
        def wait_for_compliance(session_id, blueprint_id, before, blueprint_name)
            deadline = Time.now + @timeouts[:compliance_timeout].to_f

            loop do
                current = compliance_status(session_id, blueprint_id)
                status  = current && current['lastComplianceStatus'].to_s

                if current && current['timestamp'] != before && !status.empty? &&
                   !status.match?(/pend|progress|run/i)
                    return status
                end

                if Time.now >= deadline
                    raise OperationError,
                          "Shift's compliance check of '#{blueprint_name}' did not finish within " \
                          "#{@timeouts[:compliance_timeout]}s"
                end

                sleep @timeouts[:status_poll_interval].to_f
            end
        end

        private :compliance_status, :wait_for_compliance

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

                path = self.class.path_execution(id, CONVERSION)

                # Same as the UI: {} first, and the flag only once Shift has
                # warned about running VMs. Sent up front for a powered-off
                # VM, the flag got ERSCSTEX019 (lab).
                response = begin
                    api_post(sid, RECOVERY_PORT, path, :body => {})
                rescue PoweredOnVms
                    raise unless ignore_powered_on

                    api_post(sid, RECOVERY_PORT, path, :body => { 'ignorePoweredOnVms' => true })
                end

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
        # Completion is the execution's own status, the steps are only for the
        # progress messages. If the session expires during a long conversion,
        # the next poll logs in again (#with_session).
        #
        # @param timeout [Integer, nil] overall ceiling in seconds; nil or 0
        #   waits indefinitely (the caller decides how to surface Ctrl+C)
        # @return [Hash] :status and the final :steps
        def wait_for_completion(blueprint_name, execution_id, timeout: nil, interval: nil)
            interval = (interval || @timeouts[:status_poll_interval]).to_f
            deadline = Time.now + timeout.to_f if timeout && timeout.to_f > 0
            t0       = Time.now

            blueprint_id    = api_session {|sid| find_blueprint(sid, blueprint_name)['_id'] }
            @reported_steps = []
            @reminded_at    = 0

            loop do
                # The execution's own status, not its steps: Shift adds steps
                # as the workflow goes, so all the steps listed so far can be
                # done before the disks are even converted (lab: "finished"
                # after 60s, the qcow2 showed up later).
                status = execution_record_status(blueprint_id, execution_id)
                steps  = job_steps(execution_id)

                case status
                when STATE_SUCCESS
                    return { :status => 'complete', :steps => steps }
                when STATE_FAILED
                    failed = steps.select {|s| s['status'] == STATE_FAILED }
                                  .map {|s| s['description'] }.compact
                    raise OperationError,
                          "Shift execution #{execution_id} of '#{blueprint_name}' failed" \
                          "#{failed.empty? ? '' : " at: #{failed.join(', ')}"}"
                end

                waited = (Time.now - t0).round
                report_progress(steps, waited)

                if deadline && Time.now >= deadline
                    raise OperationError,
                          "Timed out after #{waited}s waiting for execution #{execution_id} " \
                          "of blueprint '#{blueprint_name}'"
                end

                sleep interval
            end
        end

        private

        # How often to remind that a long step is still going.
        PROGRESS_REMINDER = 300

        # Says when a step starts, and every PROGRESS_REMINDER seconds that it
        # is still going. Only the innermost running steps, so a batch shows
        # one line per VM ("Converting VMDK disk ... for VM - web01") instead
        # of the "(in parallel)" step around them.
        def report_progress(steps, waited)
            running = steps.select {|s| s['status'] == STATE_RUNNING && Array(s['childStepIds']).empty? }
                           .map {|s| s['description'] }.compact
            @reported_steps ||= []
            started = running - @reported_steps

            if !started.empty?
                started.each {|step| say("Shift: #{step} (#{format_seconds(waited)})") }
                @reminded_at = waited
            elsif !running.empty? && waited - @reminded_at.to_i >= PROGRESS_REMINDER
                say("Shift: still #{running.join('; ')} (#{format_seconds(waited)})")
                @reminded_at = waited
            end

            @reported_steps |= running
        end

        def format_seconds(seconds)
            seconds < 60 ? "#{seconds}s" : "#{seconds / 60}m#{format('%02d', seconds % 60)}s"
        end

        # Every step succeeded / any step failed / still working / no steps yet.
        def classify_steps(steps)
            return :unknown if steps.empty?

            statuses = steps.map {|s| s['status'] }

            return :failed   if statuses.include?(STATE_FAILED)
            return :complete if statuses.all? {|s| s == STATE_SUCCESS }

            :running
        end

        # Each check that didn't pass, as :check (its name) and :text,
        # "source: <check>: <message> (<VMs>)".
        def failed_compliance_checks(results)
            Array(results).flat_map do |entry|
                { 'source' => 'sourceCheckResult', 'target' => 'targetCheckResult' }.flat_map do |side, key|
                    Array(entry.is_a?(Hash) ? entry[key] : nil).reject {|check| check['status'] }.map do |check|
                        resources = Array(check['failedResources']).map do |r|
                            # An object, e.g. {"powerState":"POWERED_OFF"} (lab).
                            details = r['additionalDetails']
                            details = details.map {|k, v| "#{k} #{v}" }.join(', ') if details.is_a?(Hash)
                            [r['resourceName'], details].reject {|x| x.to_s.empty? }.join(', ')
                        end
                        { :check => check['checkName'],
                          :text  => "#{side}: #{check['checkName'] || check['checkDescription']}: " \
                                    "#{check['message']}#{resources.empty? ? '' : " (#{resources.join(', ')})"}" }
                    end
                end
            end
        end

        # Look up by id first, then by name. Shift doesn't enforce unique
        # names, so we pass around the id for blueprints we create.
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

        # All sites with their details. The list endpoint leaves out the
        # environments, so each site is fetched separately.
        def load_sites(session_id)
            api_list(session_id, SETUP_PORT, PATH_SITES).map do |site|
                api_get(session_id, SETUP_PORT, self.class.path_site(site['_id']))
            end
        end

        def site_ids(source, source_env, target)
            { :source_site     => source['_id'],
              :source_virt_env => source_env['_id'],
              :source_name     => source['name'],
              :target_site     => target && target['_id'],
              :target_virt_env => target && target['virtualizationEnvironments'].first['_id'],
              :target_name     => target && target['name'] }
        end

        # Returns the vmware source site for this vCenter and its virt env,
        # or nil if there isn't one.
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

        # Returns the KVM target site with the same ONTAP as the source, or
        # failing that one with no ONTAP at all, or nil.
        #
        # A freshly created target site has no ONTAP. Shift links the source's
        # ONTAP to it when the first resource group is created (checked in the
        # lab). There's nothing else to match on, the KVM environment has no
        # endpoint or credentials since Shift converts on the source volume.
        def find_target_site(sites, source)
            ontap = storage_endpoints(source)
            kvm   = sites.select do |site|
                site['hypervisor'] == 'kvm' && site_purpose(site) == 'target' &&
                    !Array(site['virtualizationEnvironments']).empty?
            end

            matches = kvm.select {|site| storage_endpoints(site).any? {|e| ontap.any? {|o| same_host?(e, o) } } }
            matches = kvm.select {|site| storage_endpoints(site).empty? } if matches.empty?

            if matches.length > 1
                raise OperationError,
                      "Several KVM target sites could take the VMs of source site '#{source['name']}': " \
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
                "'#{source['name']}' (#{storage_endpoints(source).join(', ')}), or has none yet. " \
                "Target sites: #{describe_sites(sites, 'target')}."
        end

        # Same body NetApp's client uses to create a source site. Shift only
        # checks the vCenter and ONTAP certificates with :verify_tls, otherwise
        # self-signed is fine (that's also how the UI-created sites look).
        #
        # Not sure which trust store Shift checks against when verification is
        # on. It's Node.js on Windows, which may not use the Windows store.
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

        # Copied from what the Shift UI sends for a KVM target site. The ONTAP
        # entry is blank on purpose, same as the UI: Shift links the source's
        # ONTAP itself when the first resource group is created. Sending the
        # ONTAP details or the source's storage env _id didn't help, the site
        # still came out with no ONTAP.
        def target_site_payload(ontap)
            { 'name'                       => "oneswap-kvm-#{ontap[:endpoint]}",
              'connectorId'                => connector_id,
              'sitePurpose'                => { '_id' => '2' },
              'location'                   => { '_id' => '1' },
              'hypervisor'                 => 'kvm',
              'storageType'                => 'ontap_nfs',
              'virtualizationEnvironments' => [{
                  'provider'    => { '_id' => '4' },
                  'version'     => '7',
                  'credentials' => { 'endPoint' => '', 'loginId' => '', 'password' => '' }
              }],
              'storageEnvironments'        => [{
                  'provider'    => { '_id' => '2' },
                  'version'     => '9',
                  'credentials' => { 'endPoint' => '', 'loginId' => '', 'password' => '',
                                     'skipSSLValidation' => false }
              }],
              'sddcEnvironments'           => [] }
        end

        def ontap_environment(ontap)
            { 'provider'    => { '_id' => '2' },
              'version'     => '9',
              'credentials' => { 'endPoint'          => ontap[:endpoint],
                                 'loginId'           => ontap[:user],
                                 'password'          => ontap[:password],
                                 'skipSSLValidation' => !@verify_tls } }
        end

        # Creating a source site also kicks off its discovery, the VMs show up
        # right away.
        def create_site(session_id, payload)
            response = api_post(session_id, SETUP_PORT, PATH_SITES, :body => payload)
            id       = created_id(session_id, response, PATH_SITES, payload['name'], 'site')

            say("Created Shift site '#{payload['name']}' (#{id}).")
            id
        end

        def say(message)
            @notify ? @notify.call(message) : @logger.info("NetApp Shift: #{message}")
        end

        # Taken from the tenant in the login response. There's only one
        # connector and its id is literally "connector_id".
        def connector_id
            return @connector_id if @connector_id

            raise OperationError, 'Shift session: the login response lists no connector'
        end

        def site_purpose(site)
            site.dig('sitePurpose', 'key')
        end

        # Compare hosts by name or resolved IP. A site registered with an IP
        # still has to match --vcenter given as a hostname, otherwise we'd
        # create a duplicate site.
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

        # "name (endpoint), ..." for the sites with this purpose, used in errors.
        def describe_sites(sites, purpose)
            list = sites.select {|site| site_purpose(site) == purpose }.map do |site|
                ends = Array(site['virtualizationEnvironments'])
                       .map {|ve| ve.dig('credentials', 'endPoint').to_s }
                       .reject(&:empty?)
                ends.empty? ? site['name'] : "#{site['name']} (#{ends.join(', ')})"
            end

            list.empty? ? '(none)' : list.join(', ')
        end

        # { VM id => name of the resource group it's in }
        def resource_groups_by_vm(session_id)
            api_list(session_id, SETUP_PORT, PATH_RESOURCE_GROUPS).each_with_object({}) do |rg, acc|
                Array(rg['vms']).each {|vm| acc[vm['_id']] = rg['name'] }
            end
        end

        # Look up the source VMs by name, in the order given. Shift only knows
        # about VMs from its last discovery, so rediscover if one is missing.
        def resolve_source_vms(sites, names)
            vms     = source_vms(sites)
            missing = names - vms.map {|vm| vm['name'] }

            unless missing.empty?
                say("Shift has not discovered #{missing.join(', ')} yet; rediscovering source site " \
                    "'#{sites[:source_name]}'...")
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

        # Shift only allows a VM in one resource group, so fail early and say
        # which group (and blueprint) already has it.
        def ensure_unprotected!(session_id, vms)
            held = vms.select {|vm| vm['protected'] }
            return if held.empty?

            groups = api_list(session_id, SETUP_PORT, PATH_RESOURCE_GROUPS)
            plans  = api_list(session_id, SETUP_PORT, PATH_BLUEPRINTS)

            list = held.map do |vm|
                group = groups.find {|rg| Array(rg['vms']).any? {|v| v['_id'] == vm['_id'] } }
                next vm['name'] unless group

                # List the group's blueprints so the user knows what to pass
                # to --shift-blueprint (e.g. the one an earlier run created).
                bps = plans.select do |bp|
                    Array(bp['protectionGroups']).any? {|rg| rg['_id'] == group['_id'] }
                end.map {|bp| "'#{bp['name']}' (#{bp['_id']})" }

                "#{vm['name']} (resource group '#{group['name']}'" \
                    "#{bps.empty? ? '' : ", blueprint #{bps.join(', ')}"})"
            end

            raise OperationError,
                  "Already in a Shift resource group: #{list.join(', ')}. A VM can only be in " \
                  'one, so convert it with --shift-blueprint and that group\'s blueprint. Add ' \
                  '--shift-cleanup to delete the blueprint and group once the VMs are imported.'
        end

        # Tells Shift to write the converted disks to the root of the ONTAP
        # volume behind the VMs' datastore.
        #
        # @return [Array] the datastoreQtreeMapping and the NFS export
        #   ("host:/path") the disks will end up on
        def qtree_mapping(session_id, sites, vms, volume)
            # Use the disks' datastores, not the VM's, since those include
            # wherever a mounted ISO lives.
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

        # Same fields the Shift UI stores for a conversion group, plus the
        # replication schedule NetApp's client sends (not used for a one-off
        # conversion). Tested in the lab, the disks land at the volume root.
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

        # Convert-only blueprint. No network mappings or guest credentials
        # since nothing gets built on the target. vmSettings has to be there
        # though: Shift picks the VMs to convert from it, and with it empty
        # every convert fails with ERSCSTEX019 ("all vms are already
        # successful"). Seen in Shift's recovery log, the only convert that
        # ran was of a blueprint the UI had filled them in for.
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
                'vmSettings'       => vms.map {|vm| vm_settings(vm) },
                'mappings'         => [],
                'ipConfig'         => { 'type' => 'do_not_config', 'targetNetworks' => [] },
                'serviceAccounts'  => [],
                # Skip Shift's in-guest prep (VMware Tools removal etc.), which
                # needs guest credentials. OneSwap does its own guest prep.
                'overridePrepareVM' => true,
                'targetDiskFormat'  => TARGET_DISK_FORMAT
            }

            # No credentials in it, and Shift's validation errors don't say
            # which VM a field belongs to.
            @logger.debug("NetApp Shift: vmSettings #{JSON.generate(payload['vmSettings'])}")
            response = api_post(session_id, SETUP_PORT, PATH_BLUEPRINTS, :body => payload)

            created_id(session_id, response, PATH_BLUEPRINTS, name, 'blueprint')
        end

        # What the UI stores in vmSettings for each VM of a KVM conversion,
        # copied from a blueprint made in the UI. Only the VM's own values
        # change, see #vm_settings.
        VM_SETTINGS = {
            'ip' => '', 'subnetMask' => nil, 'gateway' => nil, 'dnsIP' => nil,
            'powerOnFlag' => true, 'ipAllocType' => 'dynamic', 'vmGeneration' => '2',
            'isSecureBootEnable' => false, 'retainMacAddress' => false,
            'removeVMwareTools' => false, 'addVMwareTools' => nil,
            'serviceAccount' => { 'loginId' => '', 'os' => nil },
            'serviceAccountOverrideFlag' => false, 'storageClass' => nil, 'networkIps' => nil,
            'instanceType' => nil, 'keyPairName' => nil, 'securityGroupIds' => [],
            'assignPublicIp' => false, 'autoAssignPublicIp' => false,
            'elasticIpAllocationId' => '', 'ebsVolumeType' => 'gp2',
            'iamInstanceProfile' => nil, 'tags' => [], 'staticPrivateIp' => '',
            'ec2NetworkOverrides' => [], 'removeQEMUAgent' => nil
        }.freeze

        # vmSettings entry for a VM, from Shift's own record of it.
        def vm_settings(vm)
            params = vm['providerParams'] || {}
            host   = params['host'] || {}

            networks = Array(params['networks']).map do |net|
                { 'name'          => net['name'],
                  'uuid'          => net['uuid'],
                  'vlanId'        => net['vlanId'],
                  'portGroupType' => port_group_type(net),
                  'hostName'      => { 'uuid' => host['uuid'], 'name' => host['name'] } }
            end

            # Shift requires the name on create but doesn't store it, which is
            # why the UI's stored entries don't have it. NetApp's client sends it.
            VM_SETTINGS.merge('vm'             => { '_id' => vm['_id'] },
                              'name'           => vm['name'],
                              'numCPUs'        => vm['numCPUs'],
                              'memoryMB'       => vm['memoryMB'],
                              'networkDetails' => networks)
        end

        # The network uuid is base64 of "nw-><env id>-><name>_<type>", e.g.
        # "...->vms_STANDARD_PORTGROUP", which is where the UI gets the type.
        def port_group_type(net)
            net['uuid'].to_s.unpack1('m').split('->').last.to_s.delete_prefix("#{net['name']}_")
        end

        # Id of an object we just created. NetApp's client reads '_id' from the
        # response. If it's missing we look the object up by name, which is
        # unique since we put a timestamp in it.
        def created_id(session_id, response, path, name, kind)
            id = response.is_a?(Hash) ? response['_id'] : nil
            id ||= api_list(session_id, SETUP_PORT, path).find {|o| o['name'] == name }&.dig('_id')

            raise OperationError, "Shift accepted the #{kind} '#{name}' but returned no id" if id.nil?

            # INFO so the log always has the id. Clearing an execution needs it,
            # and Shift stops showing it once the blueprint is deleted.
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

        public

        # End the session, if one is open. Also done at exit.
        def close
            sid, @session_id = @session_id, nil
            return unless sid

            api_request(Net::HTTP::Post, SESSION_PORT, '/api/tenant/session/end',
                        :body => { 'sessionId' => sid }, :session => sid)
        rescue StandardError => e
            @logger.warn("NetApp Shift: could not end session: #{e.message}")
        end

        private

        # Yields the session id, logging in first if there's no session yet.
        # The session is kept for the next calls (and polls) and ended at
        # exit, instead of a login and logout around every call.
        def api_session
            login unless @session_id
            yield @session_id
        end

        def login
            response = api_request(Net::HTTP::Post, SESSION_PORT, '/api/tenant/session',
                                   :body => { 'loginId' => @username,
                                              'password' => @password })

            sid = response.dig('session', '_id') || deep_find(response, '_id')

            raise OperationError, 'Shift session: no session id in response' if sid.nil?

            @session_id   = sid
            @connector_id = Array(response.dig('tenant', 'connectors')).first&.dig('_id')

            unless @close_at_exit
                @close_at_exit = true
                at_exit { close }
            end

            sid
        end

        # Runs a request with the current session. When it has expired Shift
        # answers 401 (ETSCVSES002: Active session not found), so log in again
        # and retry once.
        def with_session(session_id)
            yield @session_id || session_id
        rescue OperationError => e
            raise unless e.http_status == 401

            @logger.debug("NetApp Shift: session expired, logging in again (#{e.message})")
            login
            yield @session_id
        end

        def api_get(session_id, port, path, timeout: nil)
            with_session(session_id) do |sid|
                api_request(Net::HTTP::Get, port, path, :session => sid, :timeout => timeout)
            end
        end

        def api_post(session_id, port, path, body: nil, timeout: nil)
            with_session(session_id) do |sid|
                api_request(Net::HTTP::Post, port, path, :session => sid, :body => body, :timeout => timeout)
            end
        end

        # A file, such as the log zip.
        def api_download(session_id, port, path)
            with_session(session_id) do |sid|
                api_request(Net::HTTP::Get, port, path, :session => sid, :timeout => 300, :raw => true)
            end
        end

        def api_delete(session_id, port, path)
            with_session(session_id) {|sid| api_request(Net::HTTP::Delete, port, path, :session => sid) }
        end

        # GET a setup collection and return its 'list'. So far the appliance
        # has always returned everything in one page (30 VMs), and the page
        # size isn't documented, so we just warn if it looks truncated.
        def api_list(session_id, port, path)
            response = api_get(session_id, port, path)
            list     = Array(response['list'])
            total    = response['totalCount']

            if total.is_a?(Integer) && total > list.length
                @logger.warn("NetApp Shift: #{path} returned #{list.length} of #{total} entries")
            end

            list
        end

        # Shift ships with a self-signed cert, so we accept it by default like
        # NetApp's client does. With :verify_tls it's checked against the
        # system trust store (SSL_CERT_FILE and SSL_CERT_DIR work too).
        def tls_verify_mode
            @verify_tls ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE
        end

        # One JSON request.
        # @param raw [Boolean] return the body as is instead of parsed JSON
        def api_request(method_class, port, path, body: nil, session: nil, timeout: nil, raw: false)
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
            return response.body.to_s if raw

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

            if [ERR_ALREADY_EXECUTED, ERR_ALREADY_CONVERTED].include?(code) ||
               message.to_s.match?(/No further execution is allowed/i)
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
