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

# shift_logs.rb
#
# Downloads the NetApp Shift Toolkit appliance's own logs (a zip of all its
# service logs) into the current directory, for troubleshooting or a support
# case. A failed Shift request usually has its real reason in there, e.g. in
# recovery-combined-<date>.log.
#
#   shift_logs.rb         # the last 24 hours
#   shift_logs.rb 6       # the last 6 hours
#
# Reads :shift:, :shift_user:, :shift_pass: and :shift_verify_cert: from
# /etc/one/oneswap.yaml, or the file in CONFIG.

require 'yaml'

HELPER = [File.expand_path('../netapp_shift_helper.rb', __dir__),
          '/usr/lib/one/ruby/cli/one_helper/netapp_shift_helper.rb'].find {|f| File.exist?(f) }
abort 'Cannot find netapp_shift_helper.rb; is OneSwap installed?' unless HELPER
require HELPER

hours = (ARGV.first || 24).to_i
abort "Usage: #{$PROGRAM_NAME} [hours]" if ARGV.length > 1 || hours < 1

config = ENV['CONFIG'] || '/etc/one/oneswap.yaml'
cfg = YAML.load_file(config).transform_keys {|k| k.to_s.sub(/^:/, '').to_sym }
abort "#{config} has no :shift:, :shift_user: and :shift_pass:." unless cfg[:shift] && cfg[:shift_user] && cfg[:shift_pass]

shift = NetAppShift::Helper.new(:server     => cfg[:shift],
                                :username   => cfg[:shift_user],
                                :password   => cfg[:shift_pass],
                                :verify_tls => cfg[:shift_verify_cert] ? true : false)

puts "Asking #{shift.server} for its logs of the last #{hours} hour(s)..."

begin
    name, zip = shift.log_bundle(hours)
rescue NetAppShift::Error => e
    abort e.message
end

File.binwrite(name, zip)
puts "Saved #{File.expand_path(name)} (#{(zip.bytesize / 1024.0 / 1024).round(1)} MiB)."
