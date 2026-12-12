# frozen_string_literal: true
#
# Pins the hosts whose ledger client runs backend "dual" (design 13 M6):
# exactly pro-dev. A list that is emptied or widened fails here, so enabling
# or rolling back a host is a deliberate edit of this test too.
#
#   ruby cookbooks/cos-ledger-client/test/test-dual-hosts.rb [<default.rb>]
EXPECTED = %w[pro-dev].freeze
path = ARGV[0] || File.expand_path("../default.rb", __dir__)
text = File.read(path, encoding: "UTF-8")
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
# The recipe's decision (binding.rb), per host: pro-dev gets dual; other
# hosts, near-miss names included, get files.
eval(File.read(File.join(File.dirname(path), "binding.rb"), encoding: "UTF-8"), TOPLEVEL_BINDING) # rubocop:disable Security/Eval
check("the recipe takes the backend from the binding decision") do
  text.lines.map(&:strip).count("backend = ledger_binding[:backend]") == 1 &&
    text.include?("dual_hosts: dual_hosts, mac_hosts: mac_hosts")
end
backend = lambda do |hostname|
  CosLedgerClientBinding.decide(label: nil, hostname: hostname, darwin: false, boundary: nil,
                                dual_hosts: hosts || [], mac_hosts: [])[:backend]
end
check("pro-dev resolves to backend dual") { backend.call("pro-dev") == "dual" }
%w[pro neo pro-dev2 prodev dev].each do |other|
  check("#{other} resolves to backend files") { backend.call(other) == "files" }
end
# Work and excluded labels get no personal backend at all. Since SH1-678 N1 a work binding carries its own
# local backend ("files" by default), so the check is: not personal, and never dual.
%w[work-pro sh1-cloud work-claude air].each do |label|
  check("label #{label} gets no personal backend") do
    b = CosLedgerClientBinding.decide(label: label, hostname: "pro-dev", darwin: false, boundary: nil,
                                      dual_hosts: hosts || [], mac_hosts: [])
    b[:kind] != "personal" && b[:backend] != "dual" && (b[:kind] == "work" ? b[:backend] == "files" : b[:backend].nil?)
  end
end

puts "#{$pass} passed, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
