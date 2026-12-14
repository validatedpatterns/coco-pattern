# The workload's Init-Data: it pins the CVM's certificate and nothing else
# about the CVM, and its digest is what the CVM's resource policy releases
# the secret to. materialise.sh fills in the KBS host, the certificate and
# the Kata Agent policy. The port is a fixed contract with the chart: 8080,
# the Trustee CVM Service.
version = "0.1.0"
algorithm = "sha256"

[data]
"aa.toml" = '''
[token_configs]
[token_configs.coco_as]
url = "https://{{KBS_HOST}}:8080"

[token_configs.kbs]
url = "https://{{KBS_HOST}}:8080"
cert = """
{{CERT}}"""

'''

"cdh.toml" = '''
socket = 'unix:///run/confidential-containers/cdh.sock'
credentials = []

[kbc]
name = "cc_kbc"
url = "https://{{KBS_HOST}}:8080"
kbs_cert = """
{{CERT}}"""

'''

"policy.rego" = '''
{{POLICY}}'''
