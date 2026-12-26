POST {{base_url}}/v1/explain-check
Authorization: Bearer {{api_key}}
Content-Type: application/json
{
  "consistency": {"mode": "fullyConsistent"},
  "context": {"values": {}},
  "subject": {"kind": "id", "objectType": "user", "objectId": "explain-hurl-missing-user"},
  "permission": "view",
  "object": {"objectType": "space", "objectId": "explain-hurl-missing-space"}
}
HTTP 200
[Asserts]
jsonpath "$.decision.result" == "denied"
jsonpath "$.tree.step.kind" == "relation"
jsonpath "$.tree.step.relation" == "view"
jsonpath "$.tree.outcome.decision.result" == "denied"
jsonpath "$.tree.children" count > 0
jsonpath "$.schemaHash" isString
jsonpath "$.checkedAt" isString
jsonpath "$.profile.storeReads" > 0

POST {{base_url}}/v1/explain-check
X-En-Api-Key: {{api_key}}
Content-Type: application/json
{
  "consistency": {"mode": "fullyConsistent"},
  "context": {"values": {}},
  "subject": {"kind": "id", "objectType": "user", "objectId": "alice"},
  "permission": "not_a_permission",
  "object": {"objectType": "space", "objectId": "project-x"}
}
HTTP 400
[Asserts]
jsonpath "$.code" == "unknown_relation"
