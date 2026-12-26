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

GET {{base_url}}/v1/schema/model
X-En-Api-Key: {{api_key}}
HTTP 200
[Asserts]
jsonpath "$.hash" isString
jsonpath "$.objectTypes[?(@.name == 'user')].name" == "user"
jsonpath "$.objectTypes[?(@.name == 'space')].name" == "space"
jsonpath "$.caveats" isCollection

GET {{base_url}}/v1/schema/model
HTTP 401
[Asserts]
jsonpath "$.code" == "unauthenticated"
