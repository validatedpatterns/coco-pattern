# The CVM's Init-Data: no attestation of anything outside the guest. Its CDH
# talks to the Bootstrap Helper's guest-loopback proxy (fixed contract: port
# 8081, matching the chart), which relays RCAR to whichever Security Operator
# is releasing a Share.
# materialise.sh fills in the Kata Agent policy at the end.
version = "0.1.0"
algorithm = "sha256"

[data]
"aa.toml" = '''
[token_configs.kbs]
url = "http://127.0.0.1:8081"
'''

"cdh.toml" = '''
socket = "unix:///run/confidential-containers/cdh.sock"
credentials = []

[kbc]
name = "cc_kbc"
url = "http://127.0.0.1:8081"
'''

"policy.rego" = '''
{{POLICY}}'''
