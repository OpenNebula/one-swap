# Unit-style checks for the NetApp Shift conversion mode in oneswap_helper.rb.
# Run with: ruby tests/netapp_shift_mode_test.rb

require 'fileutils'
require 'logger'
require 'minitest/autorun'
require 'tmpdir'

module OpenNebulaHelper
    class OneHelper; end
end

module Kernel
    alias oneswap_test_original_require require

    def require(path)
        return true if ['one_helper', 'opennebula'].include?(path)

        oneswap_test_original_require(path)
    end
end

require_relative '../oneswap_helper'

# Minimal stand-in for Process::Status
FakeStatus = Struct.new(:ok) do
    def success?
        ok
    end
end

class NetAppShiftModeTest < Minitest::Test

    def helper(options = {})
        OneSwapHelper.allocate.tap do |h|
            h.instance_variable_set(:@options, options)
            h.instance_variable_set(:@logger, Logger.new(File::NULL))
        end
    end

    # Helper wired for run_shift_conversion: n vCenter disks, quiet preflight,
    # captured commands and imports. Returns [helper, commands, imported].
    def conversion_helper(mount, work_dir, disk_count, options = {})
        h = helper({ :name        => 'web01',
                     :shift       => 'https://shift.local',
                     :shift_mount => mount,
                     :work_dir    => work_dir }.merge(options))

        commands = []
        imported = nil

        h.define_singleton_method(:local_path_image_allocation_preflight!) { nil }
        h.define_singleton_method(:warn_unreadable_kernel_for_libguestfs) {|_env| nil }
        h.define_singleton_method(:vc_virtual_disks) { Array.new(disk_count, :disk) }
        h.define_singleton_method(:new_netapp_shift) {|_opts| NetAppShift::Helper.allocate }
        h.define_singleton_method(:run_cmd_report) do |cmd, _out = false, **_kw|
            commands << cmd
            ['', FakeStatus.new(true)]
        end
        h.define_singleton_method(:create_one_images) do |disks, format|
            # Shift writes qcow2 disks.
            raise "unexpected format #{format}" unless format == 'qcow2'

            imported = disks
            [{ :id => 1, :os => false }]
        end
        h.instance_variable_set(:@props,
                                'config' => { :hardware => { :memoryMB => 2048, :numCPU => 4 } })

        [h, commands, proc { imported }]
    end

    # Skipping the conversion, the disks are meant to be there already, so
    # there's no wait for them (after a conversion there is, 5 minutes).
    def test_missing_disk_raises_before_any_command
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                h, commands, = conversion_helper(mount, work_dir, 1, :shift_skip_conversion => true)

                err = assert_raises(NetAppShift::Error) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'web01.qcow2'
                assert_empty commands
            end
        end
    end

    # Copied disks stay on the mount, and --shift-cleanup deletes them later.
    def test_cleanup_remembers_the_disks_left_on_the_mount
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                disk = File.join(mount, 'web01.qcow2')
                File.write(disk, 'x')

                h, = conversion_helper(mount, work_dir, 1, :shift_cleanup => true)
                h.define_singleton_method(:image_state) {|_id| 'READY' }
                h.send(:run_shift_conversion)

                assert_equal [disk], h.instance_variable_get(:@shift_leftover_disks)
            end
        end
    end

    # Not while OpenNebula may still be reading them.
    def test_cleanup_leaves_disks_of_images_not_ready
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, = conversion_helper(mount, work_dir, 1, :shift_cleanup => true)
                h.define_singleton_method(:image_state) {|_id| 'LOCKED' }
                h.send(:run_shift_conversion)

                assert_nil h.instance_variable_get(:@shift_leftover_disks)
            end
        end
    end

    def test_single_disk_uses_i_disk_in_place
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                disk = File.join(mount, 'web01.qcow2')
                File.write(disk, 'x')

                h, commands, imported = conversion_helper(mount, work_dir, 1)
                h.send(:run_shift_conversion)

                assert_equal 1, commands.size
                assert_includes commands.first, 'virt-v2v-in-place'
                assert_includes commands.first, "-i disk #{disk}"
                assert_includes commands.first, '--machine-readable'

                # imported straight from the mount, no copy anywhere
                assert_equal [disk], imported.call
                assert File.exist?(disk)
                assert_empty Dir.children(work_dir)
            end
        end
    end

    def test_multi_disk_uses_libvirtxml_with_ordered_disks
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                disks = ['web01.qcow2', 'web01_1.qcow2', 'web01_2.qcow2']
                        .map {|f| File.join(mount, f) }
                disks.each {|d| File.write(d, 'x') }

                h, commands, imported = conversion_helper(mount, work_dir, 3)
                h.send(:run_shift_conversion)

                assert_includes commands.first, '-i libvirtxml'

                xml_path = File.join(work_dir, 'web01-shift-domain.xml')
                assert File.exist?(xml_path)

                xml = File.read(xml_path)
                # all three disks referenced, in device order
                positions = disks.map {|d| xml.index("file='#{d}'") }
                assert positions.all?, "missing disk in domain XML: #{xml}"
                assert_equal positions.sort, positions

                assert_equal disks, imported.call
            end
        end
    end

    # virt-v2v reads /domain/memory/text() as an integer, so a pretty-printed
    # document ("\n    4096\n  ") makes it bail before it looks at the disks.
    def test_domain_xml_text_nodes_carry_no_whitespace
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                ['web01.qcow2', 'web01_1.qcow2'].each {|f| File.write(File.join(mount, f), 'x') }

                h, = conversion_helper(mount, work_dir, 2)
                h.send(:run_shift_conversion)

                doc = REXML::Document.new(
                    File.read(File.join(work_dir, 'web01-shift-domain.xml'))
                )

                ['/domain/name', '/domain/memory', '/domain/vcpu', '/domain/os/type'].each do |xpath|
                    text = doc.elements[xpath].text
                    refute_nil text, "#{xpath} has no text"
                    assert_equal text.strip, text, "#{xpath} text is padded: #{text.inspect}"
                end

                assert_equal '2048', doc.elements['/domain/memory'].text
                assert_match(/\A\d+\z/, doc.elements['/domain/vcpu'].text)
            end
        end
    end

    def test_failed_morph_raises_and_skips_import_when_strict
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, _commands, imported = conversion_helper(mount, work_dir, 1,
                                                           :shift_strict_morph => true)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    ['', FakeStatus.new(false)]
                end

                err = assert_raises(RuntimeError) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'virt-v2v-in-place failed'
                assert_nil imported.call
            end
        end
    end

    # virt-v2v's real error arrives as --machine-readable JSON on stdout. The
    # terminal usually shows only teardown noise, so the JSON has to be the
    # thing that reaches the operator.
    def test_failure_surfaces_the_machine_readable_error
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, = conversion_helper(mount, work_dir, 1, :shift_strict_morph => true)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    out = [
                        '{"type":"message","message":"Opening the source"}',
                        '{"type":"error","message":"inspection could not detect the source guest"}',
                        'fsync: Input/output error'
                    ].join("\n")
                    [out, FakeStatus.new(false)]
                end

                err = assert_raises(RuntimeError) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'inspection could not detect the source guest'
            end
        end
    end

    # virt-v2v refuses guests it does not recognise (Alpine, other minimal
    # distributions). Many of those boot on KVM unmodified, so the error has
    # to point at the flag rather than just failing.
    def test_unsupported_guest_error_names_the_flag
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, = conversion_helper(mount, work_dir, 1, :shift_strict_morph => true)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    ['{"type":"error","message":"virt-v2v is unable to convert this ' \
                     'guest type (linux/alpinelinux)"}', FakeStatus.new(false)]
                end

                err = assert_raises(RuntimeError) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'linux/alpinelinux'
                assert_includes err.message, '--shift-skip-morph'
            end
        end
    end

    def test_skip_morph_imports_without_running_virt_v2v
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                disks = ['web01.qcow2', 'web01_1.qcow2'].map {|f| File.join(mount, f) }
                disks.each {|d| File.write(d, 'x') }

                h, commands, imported = conversion_helper(mount, work_dir, 2,
                                                          :shift_skip_morph => true)
                capture_io { h.send(:run_shift_conversion) }

                assert_empty commands
                assert_equal disks, imported.call
                # no domain XML needed when the morph is skipped
                assert_empty Dir.children(work_dir)
            end
        end
    end

    def test_failure_without_json_falls_back_to_the_tail
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, = conversion_helper(mount, work_dir, 1, :shift_strict_morph => true)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    ['something broke', FakeStatus.new(false)]
                end

                err = assert_raises(RuntimeError) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'something broke'
            end
        end
    end

    def test_libguestfs_path_exported_to_command
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, commands, = conversion_helper(mount, work_dir, 1,
                                                 :libguestfs_path => '/var/lib/one/appliance')
                # Exercise the real runner: the environment is supplied separately,
                # rather than embedded in the shell command.
                h.singleton_class.send(:remove_method, :run_cmd_report)
                h.define_singleton_method(:show_wait_spinner) {|&block| block.call }
                original = Open3.method(:capture3)
                begin
                    Open3.define_singleton_method(:capture3) do |env, command|
                        commands << [env, command]
                        ['', '', FakeStatus.new(true)]
                    end
                    h.send(:run_shift_conversion)
                ensure
                    Open3.define_singleton_method(:capture3, original)
                end
                assert_equal({ 'LIBGUESTFS_PATH' => '/var/lib/one/appliance' }, commands.first[0])
                assert_match(/^virt-v2v-in-place/, commands.first[1])
            end
        end
    end

    # By default a failed morph only warns. The disks are imported as-is and
    # the user is told what failed so they can fix it by hand.
    def test_failed_morph_warns_and_imports_by_default
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                disk = File.join(mount, 'web01.qcow2')
                File.write(disk, 'x')

                h, _commands, imported = conversion_helper(mount, work_dir, 1)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    ['{"type":"error","message":"inspection could not detect the source guest"}',
                     FakeStatus.new(false)]
                end

                out, = capture_io { h.send(:run_shift_conversion) }

                assert_equal [disk], imported.call
                assert_includes out, 'Warning: the OS morph of web01 failed'
                assert_includes out, "Command: virt-v2v-in-place -if qcow2 -i disk #{disk}"
                assert_includes out, 'inspection could not detect the source guest'
                assert_includes out, '--shift-strict-morph'
            end
        end
    end

    def test_unsupported_guest_warning_names_the_skip_flag
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                File.write(File.join(mount, 'web01.qcow2'), 'x')

                h, = conversion_helper(mount, work_dir, 1)
                h.define_singleton_method(:run_cmd_report) do |_cmd, _out = false, **_kw|
                    ['{"type":"error","message":"virt-v2v is unable to convert this ' \
                     'guest type (linux/alpinelinux)"}', FakeStatus.new(false)]
                end

                out, = capture_io { h.send(:run_shift_conversion) }

                assert_includes out, '--shift-skip-morph'
            end
        end
    end

    def test_zero_disks_raises
        Dir.mktmpdir do |mount|
            Dir.mktmpdir do |work_dir|
                h, = conversion_helper(mount, work_dir, 0)

                err = assert_raises(RuntimeError) { h.send(:run_shift_conversion) }

                assert_includes err.message, 'no virtual disks'
            end
        end
    end

end

# Fake NetAppShift::Helper for the orchestration tests. Mirrors the real
# client's contract: reads return data, actions raise on failure.
class FakeShift

    attr_reader :calls

    def initialize(responses = {})
        @responses = responses
        @calls     = []
    end

    def verbs
        @calls.map(&:first)
    end

    def blueprint_execution_state(blueprint)
        @calls << [:state, blueprint]
        replay(:state, nil)
    end

    def blueprint_vm_names(blueprint)
        @calls << [:vm_names, blueprint]
        replay(:vm_names)
    end

    def run_compliance_check(blueprint)
        @calls << [:compliance, blueprint]
        replay(:compliance, [])
    end

    def trigger_conversion(blueprint, ignore_powered_on: false)
        @calls << [:trigger, blueprint, ignore_powered_on]
        replay(:trigger)
    end

    def wait_for_completion(blueprint, execution_id, timeout: nil)
        @calls << [:wait, blueprint, execution_id, timeout]
        replay(:wait, { :status => 'complete' })
    end

    private

    # A stored exception is raised; anything else is returned.
    def replay(key, default = :__required__)
        value = @responses.fetch(key) do
            raise "test: FakeShift has no :#{key} response" if default == :__required__

            default
        end

        raise value if value.is_a?(Class) && value <= StandardError
        raise value if value.is_a?(StandardError)

        value
    end

end

class ShiftExecuteBlueprintTest < Minitest::Test

    OPTIONS = {
        :shift               => 'https://shift.local',
        :shift_user          => 'admin',
        :shift_pass          => 'p',
        :shift_blueprint     => 'bp1',
        :shift_mount         => '/mnt/shift',
        :shift_wait_timeout  => 3600
    }.freeze

    def orchestration_helper(fake)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.instance_variable_set(:@verbose, true) # short-circuits apply_verbosity
        h.define_singleton_method(:check_one_connectivity) { nil }
        h.define_singleton_method(:local_path_image_allocation_preflight!) { nil }
        h.define_singleton_method(:new_netapp_shift) {|_opts| fake }
        h
    end

    def run_it(fake)
        capture_io { orchestration_helper(fake).shift_execute_blueprint(OPTIONS.dup) }
    end

    # Already converted, but the disks were moved into images since: say so
    # once, not once per VM.
    def test_already_converted_without_the_disks_fails_once
        Dir.mktmpdir do |mount|
            File.write(File.join(mount, 'web01.qcow2'), 'x')
            fake = FakeShift.new(:state => { :complete => true, :running => false, :failed => false })

            err = assert_raises(RuntimeError) do
                capture_io do
                    orchestration_helper(fake).shift_execute_blueprint(OPTIONS.merge(:shift_mount => mount),
                                                                        ['web01', 'db01'])
                end
            end

            assert_includes err.message, 'already converted db01'
            refute_includes err.message, 'web01'
        end
    end

    def test_happy_path_passes_blueprint_execution_id_and_timeout
        fake = FakeShift.new(:state => nil, :trigger => 'ex-9')

        run_it(fake)

        assert_includes fake.calls, [:compliance, 'bp1']
        assert_includes fake.calls, [:trigger, 'bp1', false]
        assert_includes fake.calls, [:wait, 'bp1', 'ex-9', 3600]
    end

    # The reported bug: a blueprint that already converted must not be
    # triggered again, it must fall through to import.
    def test_already_converted_state_skips_compliance_and_trigger
        fake = FakeShift.new(:state => { :status => 'convert_complete', :complete => true,
                                         :running => false, :failed => false,
                                         :execution_id => 'ex-1' })

        out, = run_it(fake)

        assert_equal [[:state, 'bp1']], fake.calls
        assert_includes out, 'already converted'
    end

    # And when the status endpoint does not report it, Shift's own rejection
    # of the second execution must be treated the same way.
    def test_already_executed_on_trigger_is_not_an_error
        fake = FakeShift.new(:state => nil, :trigger => NetAppShift::AlreadyExecuted)

        out, = run_it(fake)

        assert_includes out, 'already converted'
        refute_includes fake.verbs, :wait
    end

    def test_running_blueprint_attaches_to_existing_execution
        fake = FakeShift.new(:state => { :status => 'convert_inprogress', :complete => false,
                                         :running => true, :failed => false,
                                         :execution_id => 'ex-7' })

        run_it(fake)

        assert_includes fake.calls, [:wait, 'bp1', 'ex-7', 3600]
        refute_includes fake.verbs, :trigger
        refute_includes fake.verbs, :compliance
    end

    def test_failed_blueprint_raises_without_triggering
        fake = FakeShift.new(:state => { :status => 'convert_error', :complete => false,
                                         :running => false, :failed => true,
                                         :execution_id => 'ex-3' })

        err = assert_raises(RuntimeError) { run_it(fake) }

        assert_includes err.message, 'last execution failed'
        refute_includes fake.verbs, :trigger
    end

    def test_compliance_failure_becomes_a_plain_error
        fake = FakeShift.new(
            :state      => nil,
            :compliance => NetAppShift::OperationError.new('compliance check failed: nope')
        )

        err = assert_raises(RuntimeError) { run_it(fake) }

        refute_kind_of NetAppShift::Error, err
        assert_includes err.message, 'compliance check failed'
        refute_includes fake.verbs, :trigger
    end

    def test_trigger_failure_propagates
        fake = FakeShift.new(
            :state   => nil,
            :trigger => NetAppShift::OperationError.new('returned no execution id')
        )

        err = assert_raises(RuntimeError) { run_it(fake) }

        assert_includes err.message, 'no execution id'
        refute_includes fake.verbs, :wait
    end

    def test_blueprint_vm_names_delegates
        fake = FakeShift.new(:vm_names => %w[web01 db01])
        h = orchestration_helper(fake)

        assert_equal %w[web01 db01], h.shift_blueprint_vm_names(OPTIONS.dup)
    end

    def test_powered_on_vms_error_names_the_flag
        fake = FakeShift.new(
            :state   => nil,
            :trigger => NetAppShift::PoweredOnVms.new(
                "ERSCSTEX022: Cannot execute the 'convert' action - as some VMs are " \
                'still powered on.',
                :vm_names => %w[web01 db01]
            )
        )

        err = assert_raises(RuntimeError) { run_it(fake) }

        assert_includes err.message, 'still powered on'
        assert_includes err.message, 'web01, db01'
        assert_includes err.message, '--shift-ignore-running-vms'
        refute_includes fake.verbs, :wait
    end

    def test_ignore_running_vms_is_passed_through
        fake = FakeShift.new(:state => nil, :trigger => 'ex-9')

        capture_io do
            orchestration_helper(fake)
                .shift_execute_blueprint(OPTIONS.merge(:shift_ignore_running_vms => true))
        end

        assert_includes fake.calls, [:trigger, 'bp1', true]
    end

    def test_skip_compliance_still_triggers
        fake = FakeShift.new(:state => nil, :trigger => 'ex-9')

        out, = capture_io do
            orchestration_helper(fake)
                .shift_execute_blueprint(OPTIONS.merge(:shift_skip_compliance => true))
        end

        refute_includes fake.verbs, :compliance
        assert_includes fake.verbs, :trigger
        assert_includes fake.calls, [:wait, 'bp1', 'ex-9', 3600]
        assert_includes out, 'Skipping Shift compliance check'
    end

end

# Captures whatever rows a lister hands to the table renderer, standing in for
# CLIHelper::ShowTable (which needs OpenNebula's CLI libs).
class FakeTable

    attr_reader :rows, :options

    def show(rows, options)
        @rows    = rows
        @options = options
    end

end

class ShiftListingTest < Minitest::Test

    VMS = [
        { :name => 'web01', :id => 'vm-1', :resource_group => 'group1' },
        { :name => 'db01',  :id => 'vm-2', :resource_group => 'group2' }
    ].freeze

    SUMMARIES = [
        { :name => 'multidisk', :id => 'bp-1',
          :resource_groups => ['group1'], :vms => %w[web01 web02] },
        { :name => 'waves', :id => 'bp-2',
          :resource_groups => %w[group1 group2], :vms => %w[web01 web02 db01] }
    ].freeze

    OPTIONS = {
        :shift           => 'https://shift.local',
        :shift_user      => 'admin',
        :shift_pass      => 'p',
        :shift_blueprint => 'waves'
    }.freeze

    # Fake client exposing only the two read methods the listers use
    class ListShift

        def initialize(vms: VMS, summaries: SUMMARIES, sites: { :source_site => 'site-src', :target_name => 'kvm' })
            @vms = vms
            @summaries = summaries
            @sites = sites
        end

        def blueprint_vms(_bp)
            raise @vms if @vms.is_a?(StandardError)

            @vms
        end

        def blueprint_summaries
            @summaries
        end

        attr_reader :vcenter

        def source_site(vcenter)
            @vcenter = vcenter
            raise @sites if @sites.is_a?(StandardError)

            @sites
        end

        attr_reader :rediscovered

        # Shift knows web01 and db01, but not new01 yet.
        def resource_groups(_sites, names, rediscover: true)
            raise @discovery_error if rediscover && @discovery_error

            @rediscovered = rediscover
            { 'web01' => 'rg_test', 'db01' => nil }.slice(*names)
        end

        attr_writer :discovery_error

    end

    # What vCenter lists: local01 is on a datastore Shift can't convert from,
    # so it's already left out.
    VCENTER_ROWS = [{ :name => 'web01', :state => 'poweredOn' },
                    { :name => 'db01', :state => 'poweredOff' },
                    { :name => 'new01', :state => 'poweredOff' }].freeze

    def lister(shift = ListShift.new)
        table = FakeTable.new
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.instance_variable_set(:@verbose, true)
        h.define_singleton_method(:format_list) { table }
        h.define_singleton_method(:new_netapp_shift) {|_opts| shift }
        h.define_singleton_method(:list_vms) {|_opts, shift: false| shift ? :went_to_vcenter_for_shift : :went_to_vcenter }
        h.define_singleton_method(:vcenter_vm_rows) {|_opts, shift: false| [VCENTER_ROWS.map(&:dup), 1] }
        [h, table]
    end

    def test_list_vms_with_shift_lists_blueprint_vms
        h, table = lister
        h.list(OPTIONS.merge(:object => 'vms'))

        assert_equal %w[web01 db01], table.rows.map {|r| r[:name] }
        assert_equal %w[group1 group2], table.rows.map {|r| r[:resource_group] }
    end

    def test_list_vms_without_shift_still_uses_vcenter
        h, table = lister
        assert_equal :went_to_vcenter, h.list(:object => 'vms')
        assert_nil table.rows
    end

    def test_datacenters_are_never_diverted_to_shift
        h, = lister
        h.define_singleton_method(:list_datacenters) {|_opts| :went_to_vcenter }

        assert_equal :went_to_vcenter, h.list(OPTIONS.merge(:object => 'datacenters'))
    end

    def test_list_vms_sets_the_shift_column_set
        h, = lister
        h.list(OPTIONS.merge(:object => 'vms'))

        assert_equal OneSwapHelper::VOBJECT::SHIFT_VM, h.instance_variable_get(:@vobject)
    end

    def test_name_filter_applies_to_blueprint_vms
        h, table = lister
        h.list(OPTIONS.merge(:object => 'vms', :name => 'web'))

        assert_equal %w[web01], table.rows.map {|r| r[:name] }
    end

    def test_list_blueprints_summarises_each
        h, table = lister
        h.list(OPTIONS.merge(:object => 'blueprints'))

        assert_equal %w[multidisk waves], table.rows.map {|r| r[:name] }
        assert_equal [2, 3], table.rows.map {|r| r[:vm_count] }
        assert_equal ['group1', 'group1, group2'], table.rows.map {|r| r[:resource_group] }
        assert_equal OneSwapHelper::VOBJECT::BLUEPRINT, h.instance_variable_get(:@vobject)
    end

    def test_list_blueprints_needs_no_blueprint_name
        h, table = lister
        h.list(:object => 'blueprints', :shift => 'https://s',
               :shift_user => 'u', :shift_pass => 'p')

        assert_equal 2, table.rows.length
    end

    def test_missing_credentials_name_the_flags
        h, = lister

        err = assert_raises(RuntimeError) { h.list(:object => 'blueprints', :shift => 'https://s') }

        assert_includes err.message, '--shift-user'
        assert_includes err.message, '--shift-pass'
    end

    SOURCE_OPTIONS = { :object => 'vms', :shift => 'https://s', :shift_user => 'u', :shift_pass => 'p',
                       :vcenter => '192.0.2.40' }.freeze

    # Without a blueprint: vCenter's VMs, with the resource group Shift has
    # for each.
    def test_listing_vms_without_a_blueprint_lists_vcenter_vms_with_their_groups
        shift = ListShift.new
        h, table = lister(shift)

        out, = capture_io { h.list(SOURCE_OPTIONS.dup) }

        assert_equal '192.0.2.40', shift.vcenter
        assert shift.rediscovered
        assert_equal %w[web01 db01 new01], table.rows.map {|r| r[:name] }
        assert_equal ['rg_test', nil, '(not discovered)'], table.rows.map {|r| r[:resource_group] }
        assert_includes out, '1 VM(s) not shown'
        assert_includes out, "Shift still doesn't see 1 of these VM(s)"
        assert_equal OneSwapHelper::VOBJECT::SHIFT_SOURCE_VM, h.instance_variable_get(:@vobject)
    end

    # The listing still works if the rediscovery fails.
    def test_failed_rediscovery_still_lists
        shift = ListShift.new
        shift.discovery_error = NetAppShift::OperationError.new('discovery timed out')
        h, table = lister(shift)

        out, = capture_io { h.list(SOURCE_OPTIONS.dup) }

        refute shift.rediscovered
        assert_includes out, 'Could not rediscover the vCenter on Shift: discovery timed out'
        assert_equal ['rg_test', nil, '(not discovered)'], table.rows.map {|r| r[:resource_group] }
    end

    # No source site yet, so warn and list the VMs from vCenter.
    def test_listing_without_a_source_site_falls_back_to_vcenter
        missing = NetAppShift::MissingSite.new('No Shift source site has vCenter 192.0.2.40.')
        h, table = lister(ListShift.new(:sites => missing))

        out, = capture_io { h.list(SOURCE_OPTIONS.merge(:shift_ontap => '192.0.2.229')) }

        assert_equal %w[web01 db01 new01], table.rows.map {|r| r[:name] }
        # using the normal vCenter columns
        assert_equal OneSwapHelper::VOBJECT::VM, h.instance_variable_get(:@vobject)
        assert_includes out, 'No Shift source site has vCenter 192.0.2.40.'
        assert_includes out, '`oneswap convert` will create it.'
        assert_includes out, '1 VM(s) not shown'
    end

    def test_listing_without_a_target_site_says_so
        h, table = lister(ListShift.new(:sites => { :source_site => 'site-src', :source_name => 'src',
                                                    :target_name => nil }))

        out, = capture_io do
            h.list(:object => 'vms', :shift => 'https://s', :shift_user => 'u', :shift_pass => 'p',
                   :vcenter => '192.0.2.40')
        end

        assert_includes out, "no KVM target site for source site 'src'"
        assert_includes out, '--shift-ontap-user'
        assert_equal %w[web01 db01 new01], table.rows.map {|r| r[:name] }
    end

    def test_listing_source_vms_requires_vcenter
        h, = lister

        err = assert_raises(RuntimeError) do
            h.list(:object => 'vms', :shift => 'https://s', :shift_user => 'u', :shift_pass => 'p')
        end

        assert_includes err.message, '--vcenter'
    end

    def test_client_errors_become_plain_errors
        h, = lister(ListShift.new(:vms => NetAppShift::OperationError.new("Blueprint 'x' not found")))

        err = assert_raises(RuntimeError) { h.list(OPTIONS.merge(:object => 'vms')) }

        refute_kind_of NetAppShift::Error, err
        assert_includes err.message, 'not found'
    end

end

class ShiftCreateBlueprintTest < Minitest::Test

    class CreateShift

        attr_reader :created

        attr_reader :site_args

        def ensure_conversion_sites(vcenter, ontap = nil)
            @site_args = [vcenter, ontap]
            { :vcenter => vcenter[:endpoint], :source_name => 'vcenter-source',
              :target_name => 'OpenNebula Frontend' }
        end

        def create_conversion_blueprint(name, sites, names, volume: nil)
            @created = { :name => name, :sites => sites, :names => names, :volume => volume }
            { :blueprint_id => 'bp-new', :blueprint_name => "#{name}-bp",
              :resource_group_name => "#{name}-rg", :datastore => 'netapp-01-datastore',
              :export => '192.0.2.221:/vol_ds01' }
        end

    end

    def run_it(options = {})
        shift = CreateShift.new
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.instance_variable_set(:@verbose, true)
        h.define_singleton_method(:check_one_connectivity) { nil }
        h.define_singleton_method(:local_path_image_allocation_preflight!) { nil }
        h.define_singleton_method(:new_netapp_shift) {|_opts| shift }
        h.define_singleton_method(:connection_options) do |_obj, opts|
            { :host => opts[:vcenter], :user => 'administrator@vsphere.local', :password => 'vp' }
        end

        id = nil
        out, = capture_io do
            id = h.shift_create_blueprint(%w[web01 db01],
                                          { :vcenter => '192.0.2.40', :shift_mount => '/mnt/shift' }
                                            .merge(options))
        end
        [id, shift.created, out, shift]
    end

    def test_sites_get_the_vcenter_credentials_and_no_ontap_by_default
        *, shift = run_it

        vcenter, ontap = shift.site_args
        assert_equal({ :endpoint => '192.0.2.40', :user => 'administrator@vsphere.local', :password => 'vp' },
                     vcenter)
        assert_nil ontap
    end

    def test_ontap_credentials_are_passed_for_creating_sites
        *, shift = run_it(:shift_ontap => '192.0.2.229', :shift_ontap_user => 'admin',
                          :shift_ontap_pass => 'op')

        assert_equal({ :endpoint => '192.0.2.229', :user => 'admin', :password => 'op' }, shift.site_args[1])
    end

    def test_returns_the_blueprint_id_for_the_execution
        id, created, = run_it

        assert_equal 'bp-new', id
        assert_equal %w[web01 db01], created[:names]
        assert_equal '192.0.2.40', created[:sites][:vcenter]
        assert_match(/\Aoneswap-\d{8}-\d{6}\z/, created[:name])
    end

    def test_volume_is_passed_through
        _, created, = run_it(:shift_volume => 'vol_real')

        assert_equal 'vol_real', created[:volume]
    end

    def test_says_where_the_disks_land_and_that_nothing_is_deleted
        _, _, out = run_it

        assert_includes out, '192.0.2.221:/vol_ds01'
        assert_includes out, 'Both are kept afterwards, unless --shift-cleanup is given.'
    end

end

# Zero-copy import: converted disks get renamed into the image datastore.
class ShiftSwapInTest < Minitest::Test

    def helper(options = {}, ds: { :base_path => nil, :ds_mad => 'fs' }, size: 1024 * 1024 * 1024)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@options, { :shift => 'https://s', :datastore => 100 }.merge(options))
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.define_singleton_method(:datastore_paths) {|_id| ds }
        h.define_singleton_method(:qcow2_virtual_size) {|_path| size }
        h
    end

    # Mount and datastore directory on the same filesystem
    def with_dirs
        Dir.mktmpdir do |root|
            mount = File.join(root, 'mount')
            base  = File.join(root, 'mount', 'one', '100')
            FileUtils.mkdir_p(base)
            disk = File.join(mount, 'web01.qcow2')
            File.write(disk, 'disk')
            yield mount, base, disk
        end
    end

    def test_same_mount_is_renamed
        with_dirs do |mount, base, disk|
            h = helper({}, :ds => { :base_path => base, :ds_mad => 'fs' })

            assert_equal [:move, nil], h.shift_import_mode_reason([disk])
            # the probe leaves nothing behind
            assert_equal ['one', 'web01.qcow2'], Dir.children(mount).sort
            assert_empty Dir.children(base)
        end
    end

    def test_http_transfer_copies
        with_dirs do |_mount, base, disk|
            h = helper({ :http_transfer => true }, :ds => { :base_path => base, :ds_mad => 'fs' })

            mode, reason = h.shift_import_mode_reason([disk])

            assert_equal :path, mode
            assert_includes reason, 'http_transfer'
        end
    end

    def test_non_fs_datastore_copies
        with_dirs do |_mount, base, disk|
            h = helper({}, :ds => { :base_path => base, :ds_mad => 'ceph' })

            assert_equal [:path, 'datastore 100 uses DS_MAD ceph, not fs'], h.shift_import_mode_reason([disk])
        end
    end

    def test_datastore_not_on_this_host_copies
        with_dirs do |_mount, _base, disk|
            h = helper({}, :ds => { :base_path => '/nonexistent/datastores/100', :ds_mad => 'fs' })

            assert_equal :path, h.shift_import_mode_reason([disk]).first
        end
    end

    # Disks that aren't a whole number of MiB (P2V) get moved like any other,
    # into an image rounded up to the next MiB like OpenNebula's import does.
    def test_size_not_in_whole_mib_is_moved
        with_dirs do |_mount, base, disk|
            h = helper({}, :ds => { :base_path => base, :ds_mad => 'fs' }, :size => (1024 * 1024) + 512)

            assert_equal [:move, nil], h.shift_import_mode_reason([disk])
        end
    end

    def test_image_size_is_rounded_up_to_the_mib
        h = helper

        assert_equal 1024, h.image_size_mib(1024 * 1024 * 1024)
        assert_equal 11, h.image_size_mib((10 * 1024 * 1024) + 1024)
    end

    def test_another_mount_copies_only_the_data
        with_dirs do |_mount, base, disk|
            h = helper({}, :ds => { :base_path => base, :ds_mad => 'fs' })
            original = File.method(:rename)
            begin
                File.define_singleton_method(:rename) {|*_| raise Errno::EXDEV }
                mode, reason = h.shift_import_mode_reason([disk])
            ensure
                File.define_singleton_method(:rename, original)
            end

            # We copy it ourselves, only reading the data
            assert_equal :copy, mode
            assert_includes reason, 'not on the same mount'
            assert_empty Dir.children(base)
        end
    end

    def test_reason_is_printed
        with_dirs do |_mount, base, disk|
            h = helper({ :http_transfer => true }, :ds => { :base_path => base, :ds_mad => 'fs' })

            mode = nil
            out, = capture_io { mode = h.shift_import_mode([disk]) }

            assert_equal :path, mode
            assert_includes out, 'Importing through OpenNebula, which reads the full length of each disk: http_transfer'
        end
    end

    # qemu-img only reads the clusters in use, and the copy replaces the
    # empty image file with a single rename.
    def test_copy_into_image_writes_a_sparse_copy
        skip 'needs qemu-img and qemu-io' unless system('qemu-img --version && qemu-io --version',
                                                       %i[out err] => File::NULL)

        with_dirs do |_mount, base, _disk|
            Dir.mktmpdir do |other|
                disk = File.join(other, 'web01.qcow2')
                system('qemu-img', 'create', '-q', '-f', 'qcow2', disk, '64M', :exception => true)
                system('qemu-io', '-c', 'write -P 0xab 1M 1M', disk, :out => File::NULL, :exception => true)
                source = File.join(base, 'abc123')
                File.write(source, '') # the empty image OpenNebula created

                helper.copy_into_image(disk, source)

                info = JSON.parse(`qemu-img info --output=json #{source}`)
                assert_equal 'qcow2', info['format']
                assert_equal 64 * 1024 * 1024, info['virtual-size']
                assert_equal 'Images are identical.', `qemu-img compare #{disk} #{source}`.strip
                assert File.exist?(disk)
                refute File.exist?("#{source}.oneswap-copy")
            end
        end
    end

    # With root squash the chown fails, so the import should fail and say how to fix it.
    def test_root_squash_fails_the_import
        with_dirs do |_mount, base, _disk|
            source = File.join(base, 'abc123')
            File.write(source, '')
            uid = Process.method(:uid)
            chown = File.method(:chown)
            getpwnam = Etc.method(:getpwnam)
            begin
                Process.define_singleton_method(:uid) { 0 }
                File.define_singleton_method(:chown) {|*_| raise Errno::EPERM }
                Etc.define_singleton_method(:getpwnam) {|_| Struct.new(:uid, :gid).new(9869, 9869) }
                err = assert_raises(ImageImportError) { helper.own_for_datastore(source) }
            ensure
                Process.define_singleton_method(:uid, uid)
                File.define_singleton_method(:chown, chown)
                Etc.define_singleton_method(:getpwnam, getpwnam)
            end

            assert_includes err.message, 'export policy'
        end
    end

    def test_failed_copy_leaves_the_image_file_alone
        skip 'needs qemu-img' unless system('qemu-img --version', %i[out err] => File::NULL)

        with_dirs do |_mount, base, _disk|
            source = File.join(base, 'abc123')
            File.write(source, '')

            assert_raises(ImageImportError) do
                helper.copy_into_image(File.join(base, 'missing.qcow2'), source)
            end
            assert_equal '', File.read(source)
            refute File.exist?("#{source}.oneswap-copy")
        end
    end

    def test_rename_into_image_moves_without_a_copy
        with_dirs do |_mount, base, disk|
            source = File.join(base, 'abc123')
            File.write(source, '') # the empty image OpenNebula created

            helper.rename_into_image(disk, source)

            assert_equal 'disk', File.read(source)
            refute File.exist?(disk)
        end
    end

    # Deleting an image deletes its file, so a failed import moves the disks
    # back first. Images it couldn't move a disk out of are kept.
    def test_failed_import_moves_disks_back
        with_dirs do |_mount, base, disk|
            source = File.join(base, 'abc123')
            File.rename(disk, source)

            kept = helper.restore_swapped_disks([[7, source, disk]])

            assert_empty kept
            assert_equal 'disk', File.read(disk)
            refute File.exist?(source)
        end
    end

    def test_image_that_cannot_be_restored_is_kept
        with_dirs do |_mount, base, disk|
            source = File.join(base, 'abc123')
            File.rename(disk, source)
            missing_dir = File.join(base, 'gone', 'web01.qcow2')

            kept = nil
            out, = capture_io { kept = helper.restore_swapped_disks([[7, source, missing_dir]]) }

            assert_equal [7], kept
            assert File.exist?(source)
            assert_includes out, 'keeping image 7'
        end
    end

end

class ShiftDryRunTest < Minitest::Test

    SITES = { :source_site => 's1', :source_name => 'oneswap-vcenter-vc', :target_name => 'oneswap-kvm' }.freeze
    PLAN  = { :undiscovered => [], :running => [], :datastore => 'nfs-ds', :volume => 'vol1',
              :export => '192.0.2.10:/vol1' }.freeze

    class FakeShift

        def initialize(sites, plan)
            @sites = sites
            @plan  = plan
        end

        def source_site(_vcenter)
            raise @sites if @sites.is_a?(StandardError)

            @sites
        end

        def conversion_plan(_sites, _names, volume: nil)
            @plan
        end

    end

    def run_dry(options = {}, sites: SITES, plan: PLAN)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.define_singleton_method(:apply_verbosity) {|_o| nil }
        h.define_singleton_method(:check_one_connectivity) { nil }
        h.define_singleton_method(:local_path_image_allocation_preflight!) { nil }
        h.define_singleton_method(:ensure_importable_shift_vms!) {|_n, _o| nil }
        h.define_singleton_method(:connection_options) {|_k, _o| { :host => 'vc' } }
        h.define_singleton_method(:shift_import_mode_reason) {|_d| [:move, nil] }
        h.define_singleton_method(:shift_dry_run_mount) {|_e, _o, line| line.call(:ok, 'mount') }
        h.define_singleton_method(:new_netapp_shift) {|_o| FakeShift.new(sites, plan) }

        rc = nil
        out, = capture_io do
            rc = h.shift_dry_run(['web01'], { :shift_mount => '/mnt/shift', :datastore => '100' }.merge(options))
        end
        [rc, out]
    end

    def test_all_clear
        rc, out = run_dry

        assert_equal 0, rc
        assert_includes out, "ok    Disks: datastore 'nfs-ds', ONTAP volume vol1, written to the root of 192.0.2.10:/vol1"
        assert_match(/plan  Shift: create resource group 'oneswap-\d{8}-\d{6}-rg'/, out)
        assert_includes out, 'plan  Import: disks moved into the image datastore'
        assert_includes out, 'Nothing stands in the way.'
    end

    def test_missing_site_without_ontap_is_a_problem
        rc, out = run_dry({}, :sites => NetAppShift::MissingSite.new('No Shift source site has vCenter vc.'))

        assert_equal 1, rc
        assert_includes out, 'FAIL  No Shift source site has vCenter vc.'
    end

    # With the ONTAP options the conversion creates the sites itself.
    def test_missing_sites_are_created_with_ontap
        rc, out = run_dry({ :shift_ontap => '192.0.2.20' },
                          :sites => NetAppShift::MissingSite.new('No Shift source site has vCenter vc.'))

        assert_equal 0, rc
        assert_includes out, 'new   Shift source site for vc: would be created'
        assert_includes out, 'new   Shift KVM target site: would be created'
    end

    def test_running_vms_need_the_override
        rc, out = run_dry({}, :plan => PLAN.merge(:running => ['web01']))
        assert_equal 1, rc
        assert_includes out, '--shift-ignore-running-vms'

        rc, out = run_dry({ :shift_ignore_running_vms => true }, :plan => PLAN.merge(:running => ['web01']))
        assert_equal 0, rc
        assert_includes out, 'Shift converts them from a snapshot'
    end

    # Every problem shows, not just the first.
    def test_all_problems_are_listed
        rc, out = run_dry({}, :plan => PLAN.merge(:held => 'Already in a Shift resource group: web01'))

        assert_equal 1, rc
        assert_includes out, 'FAIL  Already in a Shift resource group: web01'
        assert_includes out, 'plan  Import:'
    end

end

class ShiftCleanupTest < Minitest::Test

    # Stands in for NetAppShift::Helper: the blueprint's VMs, and what got deleted.
    class FakeShift

        attr_reader :deleted

        def initialize(vms, error: nil)
            @vms     = vms
            @error   = error
            @deleted = []
        end

        def blueprint_vm_names(_bp)
            @vms
        end

        def delete_blueprint(bp)
            raise @error if @error

            @deleted << bp
        end

    end

    def helper(shift, disks)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.instance_variable_set(:@shift_leftover_disks, disks)
        h.define_singleton_method(:apply_verbosity) {|_options| nil }
        h.define_singleton_method(:new_netapp_shift) {|_options| shift }
        h
    end

    def with_disks
        Dir.mktmpdir do |mount|
            disks = ['web01.qcow2', 'web01_1.qcow2'].map {|f| File.join(mount, f) }
            disks.each {|d| File.write(d, 'x') }
            yield disks
        end
    end

    def test_deletes_the_blueprint_and_the_disks
        with_disks do |disks|
            shift = FakeShift.new(['web01'])

            capture_io { helper(shift, disks).shift_cleanup(['web01'], :shift_blueprint => 'bp-1') }

            assert_equal ['bp-1'], shift.deleted
            assert(disks.none? {|d| File.exist?(d) })
        end
    end

    def test_keeps_a_blueprint_with_other_vms
        with_disks do |disks|
            shift = FakeShift.new(['web01', 'db01'])

            out, = capture_io { helper(shift, disks).shift_cleanup(['web01'], :shift_blueprint => 'bp-1') }

            assert_empty shift.deleted
            assert_includes out, 'db01'
        end
    end

    # If Shift still has its record, the disks may be all there is to import.
    def test_failed_shift_cleanup_keeps_the_disks
        with_disks do |disks|
            shift = FakeShift.new(['web01'], :error => NetAppShift::OperationError.new('refused'))

            err = assert_raises(RuntimeError) do
                helper(shift, disks).shift_cleanup(['web01'], :shift_blueprint => 'bp-1')
            end

            assert_includes err.message, 'the converted disks were kept: refused'
            assert(disks.all? {|d| File.exist?(d) })
        end
    end

end

class ShiftClientOptionsTest < Minitest::Test

    def client(options)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@logger, Logger.new(File::NULL))
        h.new_netapp_shift({ :shift => 'https://s', :shift_user => 'u', :shift_pass => 'p' }.merge(options))
    end

    def test_certificates_are_not_verified_by_default
        assert_equal OpenSSL::SSL::VERIFY_NONE, client({}).send(:tls_verify_mode)
    end

    def test_shift_verify_cert_turns_verification_on
        assert_equal OpenSSL::SSL::VERIFY_PEER,
                     client(:shift_verify_cert => true).send(:tls_verify_mode)
    end

end

# OpenNebula's datastore drivers refuse a local PATH under RESTRICTED_DIRS
# unless it's under SAFE_DIRS, and only after the conversion is done.
class LocalPathRestrictionTest < Minitest::Test

    # Defaults for a datastore created without either attribute.
    DEFAULT_DS = { :base_path => '/nonexistent/datastores/1', :ds_mad => 'fs',
                   :safe_dirs => ['/var/tmp'], :restricted_dirs => ['/'] }.freeze

    def helper(options = {}, ds: DEFAULT_DS)
        h = OneSwapHelper.allocate
        h.instance_variable_set(:@options, { :datastore => 1 }.merge(options))
        h.define_singleton_method(:datastore_paths) {|_id| ds }
        h
    end

    def test_default_datastore_refuses_a_shift_mount
        err = assert_raises(RuntimeError) do
            helper({ :shift => 'https://s' }).ensure_datastores_allow_local_path!('/mnt/shift')
        end

        assert_includes err.message, 'datastore 1 would refuse'
        assert_includes err.message, 'SAFE_DIRS="/var/tmp /mnt/shift"'
    end

    def test_safe_dirs_allow_it
        ds = DEFAULT_DS.merge(:safe_dirs => ['/var/tmp', '/mnt/shift'])

        assert_nil helper({ :shift => 'https://s' }, :ds => ds).ensure_datastores_allow_local_path!('/mnt/shift')
    end

    def test_default_work_dir_is_allowed
        assert_nil helper.ensure_datastores_allow_local_path!('/var/tmp')
    end

    # The drivers always block their own directories, whatever the datastore says.
    def test_opennebula_directories_are_always_restricted
        ds = DEFAULT_DS.merge(:safe_dirs => [], :restricted_dirs => [])

        assert_equal '/var/lib/one/', helper.local_path_restriction('/var/lib/one/work', ds)
        assert_nil helper.local_path_restriction('/srv/work', ds)
    end

    def test_drivers_without_the_check_are_skipped
        assert_nil helper({}, :ds => DEFAULT_DS.merge(:ds_mad => 'lvm')).ensure_datastores_allow_local_path!('/mnt/x')
    end

    def test_http_transfer_is_skipped
        assert_nil helper({ :http_transfer => true }).ensure_datastores_allow_local_path!('/mnt/x')
    end

    # With a local datastore OneSwap puts the disks in itself, not OpenNebula.
    def test_shift_into_a_local_datastore_is_allowed
        Dir.mktmpdir do |root|
            base = File.join(root, 'one', '1')
            FileUtils.mkdir_p(base)
            ds = DEFAULT_DS.merge(:base_path => base)

            assert_nil helper({ :shift => 'https://s' }, :ds => ds).ensure_datastores_allow_local_path!(root)
        end
    end

    def test_vm_missing_from_vcenter_is_refused_before_converting
        options = { :shift => 'https://s', :shift_mount => '/mnt/shift' }
        h = helper(options)
        h.define_singleton_method(:vcenter_vm_names) { ['web', 'db'] }

        err = assert_raises(RuntimeError) { h.ensure_importable_shift_vms!(['web', 'typo'], options) }

        assert_equal 'Not found in vCenter: typo.', err.message
        assert_nil h.ensure_importable_shift_vms!(['web'], options)
    end

end

# Disk column in the vCenter listing: count and total size, plus datastores.
class VmDiskSummaryTest < Minitest::Test

    Disk    = Struct.new(:capacityInKB, :backing)
    Backing = Struct.new(:datastore)
    Ref     = Struct.new(:_ref)

    DATASTORES = { 'ds-nfs' => { :name => 'netapp-01', :type => 'NFS' },
                   'ds-vmfs' => { :name => 'ssd', :type => 'VMFS' } }.freeze

    def disk(gib, ds)
        Disk.new(gib * 1024 * 1024, Backing.new(Ref.new(ds)))
    end

    def summary(*disks)
        OneSwapHelper.allocate.vm_disk_summary(disks, DATASTORES)
    end

    def test_count_and_total
        assert_equal '3,9G', summary(disk(5, 'ds-nfs'), disk(1, 'ds-nfs'), disk(3, 'ds-nfs'))[:disks]
        assert_equal '1,3.5G', summary(disk(3.5, 'ds-nfs'))[:disks]
    end

    def test_nfs_only_when_every_disk_is
        assert summary(disk(5, 'ds-nfs'), disk(1, 'ds-nfs'))[:nfs]
        refute summary(disk(5, 'ds-nfs'), disk(1, 'ds-vmfs'))[:nfs]
        assert_equal 'netapp-01,ssd', summary(disk(5, 'ds-nfs'), disk(1, 'ds-vmfs'))[:datastore]
    end

    def test_disk_without_a_datastore_is_not_nfs
        refute summary(disk(5, 'ds-nfs'), Disk.new(1024, Object.new))[:nfs]
    end

end
