# frozen_string_literal: true
#
# Pins the hosts whose ledger client runs backend "dual" (design 13 M6):
# exactly pro-dev. A list that is emptied or widened fails here, so enabling
# or rolling back a host is a deliberate edit of this test too.
#
#   ruby cookbooks/cos-ledger-client/test/test-dual-hosts.rb [<default.rb>]
EXPECTED = %w[pro-dev].freeze
path = ARGV[0] || File.expand_path("../default.rb", __dir__)
text = File.read(path)
$pass = 0
$fail = 0
def check(name)
  if yield
    $pass += 1
    puts "ok   #{name}"
  else
    $fail += 1
    puts "FAIL #{name}"
  end
rescue StandardError => e
  $fail += 1
  puts "FAIL #{name}: #{e.class}: #{e.message}"
end

assignments = text.scan(/^dual_hosts = %w\[([^\]]*)\]$/)
hosts = assignments.size == 1 ? assignments.first.first.split : nil
puts "     dual_hosts: #{hosts.inspect}"
check("dual_hosts is assigned once, as a %w[] literal") { assignments.size == 1 }
check("dual_hosts lists exactly #{EXPECTED.join(", ")}") { hosts == EXPECTED }
check("dual_hosts is not empty") { hosts && !hosts.empty? }
check("dual_hosts lists no host beyond #{EXPECTED.join(", ")}") { hosts && (hosts - EXPECTED).empty? }
backend_line = 'backend = dual_hosts.include?(hostname) ? "dual" : "files"'
check("the backend is chosen from dual_hosts by host name") { text.lines.map(&:strip).count(backend_line) == 1 }
# The same expression, per host: pro-dev gets dual; other hosts, near-miss
# names included, get files.
backend = ->(hostname) { (hosts || []).include?(hostname) ? "dual" : "files" }
check("pro-dev resolves to backend dual") { backend.call("pro-dev") == "dual" }
%w[pro neo pro-dev2 prodev dev air work-pro sh1-cloud].each do |other|
  check("#{other} resolves to backend files") { backend.call(other) == "files" }
end

puts "#{$pass} passed, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
