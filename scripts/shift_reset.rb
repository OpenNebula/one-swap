#!/usr/bin/env ruby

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

# shift_reset.rb
#
# Deletes everything on a NetApp Shift Toolkit appliance: every blueprint
# (with its executions), every resource group and every site, including ones
# made in the Shift UI or by other tools. Afterwards Shift is as empty as
# after its install, and oneswap convert creates the sites again (given
# :shift_ontap*: in oneswap.yaml).
#
# Converted qcow2 disks are not touched, neither are OpenNebula images or the
# VMs in vCenter.
#
#   shift_reset.rb                  # list what would be deleted, delete nothing
#   shift_reset.rb --delete         # delete it all, after typing the appliance address
#   shift_reset.rb --delete --yes   # same, without asking
#
# Reads :shift:, :shift_user:, :shift_pass: and :shift_verify_cert: from
# /etc/one/oneswap.yaml, or the file in CONFIG.

require 'yaml'

HELPER = [File.expand_path('../netapp_shift_helper.rb', __dir__),
          '/usr/lib/one/ruby/cli/one_helper/netapp_shift_helper.rb'].find {|f| File.exist?(f) }
abort 'Cannot find netapp_shift_helper.rb; is OneSwap installed?' unless HELPER
require HELPER

delete = ARGV.include?('--delete')
yes    = ARGV.include?('--yes')
unknown = ARGV - ['--delete', '--yes']
abort "Unknown option #{unknown.join(' ')}. Usage: #{$PROGRAM_NAME} [--delete [--yes]]" unless unknown.empty?

config = ENV['CONFIG'] || '/etc/one/oneswap.yaml'
cfg = YAML.load_file(config).transform_keys {|k| k.to_s.sub(/^:/, '').to_sym }
abort "#{config} has no :shift:, :shift_user: and :shift_pass:." unless cfg[:shift] && cfg[:shift_user] && cfg[:shift_pass]

shift = NetAppShift::Helper.new(:server     => cfg[:shift],
                                :username   => cfg[:shift_user],
                                :password   => cfg[:shift_pass],
                                :verify_tls => cfg[:shift_verify_cert] ? true : false,
                                :notify     => ->(message) { puts "  #{message}" })

begin
    found = shift.inventory
rescue NetAppShift::Error => e
    abort e.message
end

# Executions of deleted blueprints have drPlan null, and deleteExecution only
# takes a blueprint id, so those can't be removed here.
orphans = found[:executions].count {|execution| execution['drPlan'].nil? }

puts "Shift appliance #{shift.server}:"
puts "  #{found[:blueprints].length} blueprint(s): #{found[:blueprints].map {|b| b['name'] }.join(', ')}"
puts "  #{found[:resource_groups].length} resource group(s): #{found[:resource_groups].map {|r| r['name'] }.join(', ')}"
puts "  #{found[:sites].length} site(s): #{found[:sites].map {|s| s['name'] }.join(', ')}"
puts "  #{found[:executions].length} execution(s)" \
     "#{orphans.zero? ? '' : ", #{orphans} of them left by deleted blueprints, which can't be removed"}"

unless delete
    puts "\nNothing was deleted. Run with --delete to delete all of the above."
    exit 0
end

unless yes
    host = URI.parse(shift.server).host
    print "\nThis deletes all of the above, including what was made in the Shift UI.\n" \
          "Type #{host} to continue: "
    abort 'Not confirmed, nothing was deleted.' unless $stdin.gets.to_s.strip == host
end

begin
    # Blueprints first, each clearing its executions so none are left
    # behind. Then the groups they didn't hold, then the sites, targets
    # before the sources they point at.
    found[:blueprints].each {|bp| shift.delete_blueprint(bp['_id']) }

    shift.inventory[:resource_groups].each do |rg|
        shift.delete_resource_group(rg['_id'])
        puts "  Deleted Shift resource group '#{rg['name']}'."
    end

    found[:sites].sort_by {|s| s.dig('sitePurpose', 'key') == 'target' ? 0 : 1 }.each do |site|
        shift.delete_site(site['_id'])
        puts "  Deleted Shift site '#{site['name']}'."
    end
rescue NetAppShift::Error => e
    abort "Stopped: #{e.message}\nRun it again to delete what is left."
end

puts 'Done.'
