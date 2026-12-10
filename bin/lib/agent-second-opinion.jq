# jq validator for agent-review-once second-opinion structured output
# (bin/lib/agent-second-opinion-schema.json), loaded with:
#   jq -L <this dir> 'include "agent-second-opinion"; ...'

def string_array:
  type == "array" and all(.[]; type == "string");

def valid_root_cause:
  type == "object"
  and (keys == ["evidence", "hypothesis"])
  and (.hypothesis | type == "string" and length > 0)
  and (.evidence | string_array);

def valid_session_health:
  type == "object"
  and (keys == ["reason", "signals", "verdict"])
  and (.verdict | type == "string" and (. == "continue" or . == "restart"))
  and (.reason | type == "string" and length > 0)
  and (.signals | string_array);

def valid_second_opinion:
  type == "object"
  and (keys == ["next_steps", "root_cause", "session_health"])
  and (.root_cause | valid_root_cause)
  and (.next_steps | string_array)
  and (.session_health | valid_session_health);
