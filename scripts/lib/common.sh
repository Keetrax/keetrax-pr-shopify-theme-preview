#!/bin/bash
# Common utility functions for Shopify theme deployment scripts

# Function to strip ANSI color codes
strip_ansi_codes() {
  local input="$1"
  # Remove ANSI escape codes
  printf '%s' "$input" | sed -E 's/\x1b\[[0-9;]*[mGKH]//g'
}

# Function to clean error messages for Slack
clean_for_slack() {
  local input="$1"
  # Remove box drawing characters and ANSI escape codes
  # Extract meaningful content from Shopify CLI output
  local cleaned
  cleaned=$(printf '%s' "$input" | \
    awk '{
      # Remove box drawing characters
      gsub(/[╭╮╰╯─│║┃┊┋╎╏]/, " ");
      # Remove ANSI escape codes
      gsub(/\x1b\[[0-9;]*[mGKH]/, "");
      # Trim leading and trailing whitespace
      gsub(/^[ \t]+|[ \t]+$/, "");
      # Collapse multiple spaces
      gsub(/  +/, " ");
      # Replace standalone "error" with "Error:"
      if ($0 == "error") $0 = "Error:";
      # Print non-empty lines
      if (length($0) > 0) print $0
    }')
  
  printf '%s' "$cleaned"
}

# Helper function: Parse JSON using Node.js instead of jq
parse_json() {
  local json_input="$1"
  local json_path="$2"
  local default_value="${3:-}"
  
  echo "$json_input" | node -e "
    const data = require('fs').readFileSync(0, 'utf8');
    if (!data.trim()) {
      console.log('$default_value');
      process.exit(0);
    }
    try {
      const obj = JSON.parse(data);
      const path = '$json_path'.split('.');
      let result = obj;
      for (const key of path) {
        if (key && result != null) {
          result = result[key];
        }
      }
      console.log(result != null ? result : '$default_value');
    } catch (error) {
      console.log('$default_value');
    }
  " 2>/dev/null || echo "$default_value"
}

# Helper function: extract the theme push result from Shopify CLI output.
# Handles both formats:
#   - legacy single-line JSON: {"theme":{"id":...,"errors":{...}}}
#   - Shopify CLI 5.x: NDJSON progress lines followed by pretty-printed
#     {"status":"success|partial","changed":...,"theme":{...},"issues":[...]}
# Prints the last top-level JSON object that has a "theme" key, compacted to
# one line, or nothing when none is found.
extract_push_json() {
  local output="$1"
  printf '%s' "$output" | node -e '
    const text = require("fs").readFileSync(0, "utf8").replace(/\x1b\[[0-9;]*[A-Za-z]/g, "");
    let found = null;
    for (let i = 0; i < text.length; i++) {
      if (text[i] !== "{") continue;
      let depth = 0, inStr = false, esc = false, end = -1;
      for (let j = i; j < text.length; j++) {
        const c = text[j];
        if (inStr) {
          if (esc) esc = false;
          else if (c === "\\") esc = true;
          else if (c === "\"") inStr = false;
          continue;
        }
        if (c === "\"") inStr = true;
        else if (c === "{") depth++;
        else if (c === "}" && --depth === 0) { end = j; break; }
      }
      if (end < 0) continue;
      try {
        const obj = JSON.parse(text.slice(i, end + 1));
        if (obj && typeof obj === "object" && obj.theme && typeof obj.theme === "object") found = obj;
        i = end;
      } catch (e) { /* not JSON at this brace; keep scanning */ }
    }
    if (found) console.log(JSON.stringify(found));
  ' 2>/dev/null || true
}

# Helper function: Safe JSON extraction with specific queries.
# Errors come from legacy theme.errors ({file: [messages]}) and from
# CLI 5.x issues ([{filePath, message}]).
extract_json_value() {
  local json_input="$1"
  local extraction_type="$2"
  
  # If json_input is empty, read from stdin
  if [ -z "$json_input" ]; then
    json_input=$(cat)
  fi
  
  printf '%s' "$json_input" | EXTRACTION_TYPE="$extraction_type" node -e '
    const type = process.env.EXTRACTION_TYPE;
    const defaults = { theme_id: "", error_count: "0", warning: "", format_errors: "" };
    let o;
    try { o = JSON.parse(require("fs").readFileSync(0, "utf8")); }
    catch (e) { console.log(defaults[type] ?? ""); process.exit(0); }
    const shortPath = (p) => {
      const m = String(p).match(/(?:^|\/)((?:assets|blocks|config|layout|locales|sections|snippets|templates)\/.+)$/);
      return m ? m[1] : String(p);
    };
    const errors = [];
    for (const [file, msgs] of Object.entries(o.theme?.errors || {})) {
      errors.push("• " + file + ": " + (Array.isArray(msgs) ? msgs.join(", ") : msgs));
    }
    for (const issue of Array.isArray(o.issues) ? o.issues : []) {
      errors.push("• " + shortPath(issue.filePath || "unknown file") + ": " + (issue.message || ""));
    }
    switch (type) {
      case "theme_id": console.log(o.theme?.id || ""); break;
      case "error_count": console.log(errors.length); break;
      case "warning": console.log(o.theme?.warning || o.warning || ""); break;
      case "format_errors": console.log(errors.join("\n")); break;
      default: console.log("");
    }
  ' 2>/dev/null || {
    case "$extraction_type" in
      error_count) echo "0" ;;
      *) echo "" ;;
    esac
  }
}

# Helper function: extract the most recent theme marker from PR comments
extract_latest_theme_marker() {
  local input_json
  input_json=$(cat)
  
  # Use a simpler approach without complex pipes
  local result
  result=$(echo "$input_json" | node -e "
    const data = require('fs').readFileSync(0, 'utf8');
    try {
      const comments = JSON.parse(data);
      if (!Array.isArray(comments) || comments.length === 0) {
        console.log('');
        process.exit(0);
      }
      
      const markers = [];
      
      // Look for theme ID markers in each comment
      comments.forEach(comment => {
        if (!comment.body) return;
        
        // Look for the theme ID marker pattern
        const regex = /<!-- SHOPIFY_THEME_ID: (\\d+) -->/g;
        let match;
        while ((match = regex.exec(comment.body)) !== null) {
          markers.push({
            id: match[1],
            created_at: comment.created_at
          });
        }
      });
      
      if (markers.length === 0) {
        console.log('');
        process.exit(0);
      }
      
      // Sort by creation date (most recent first)
      markers.sort((a, b) => new Date(b.created_at) - new Date(a.created_at));
      
      // Output only the most recent theme ID
      console.log(markers[0].id);
    } catch (error) {
      // Silent error - just return empty
      console.log('');
    }
  " 2>/dev/null)
  
  echo "$result"
}

# Export functions for use in other scripts
export -f strip_ansi_codes
export -f clean_for_slack
export -f parse_json
export -f extract_json_value
export -f extract_latest_theme_marker
