GET {{base_url}}/v1/schema
Authorization: Bearer {{api_key}}
HTTP 200
[Asserts]
header "Content-Type" contains "application/json"
jsonpath "$.source" contains "object space"
jsonpath "$.hash" startsWith "fnv1a64:"
jsonpath "$.origin" isString
jsonpath "$.loadedAt" isString

# Proxies that consume Authorization can forward X-En-Api-Key.
GET {{base_url}}/v1/schema
X-En-Api-Key: {{api_key}}
HTTP 200
[Asserts]
header "Content-Type" contains "application/json"
jsonpath "$.hash" startsWith "fnv1a64:"
