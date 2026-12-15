package libmihomo

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
)

// Paths are data, not jq source. Quote each dictionary key separately and
// accept only bounded array indices before generating transformations.
var modulePathComponent = regexp.MustCompile(`^(?:\[([0-9]{1,4}|\*|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')\]|\.?([^.\[\]]+))`)

func moduleJSONEdit(verb string, args []string) string {
	verb, strict := strings.CutPrefix(verb, "body-")
	var arity int
	switch verb {
	case "json-del", "json-delete":
		arity = 1
	case "json-replace", "json-add":
		arity = 2
	default:
		return ""
	}
	if len(args) == 0 || len(args)%arity != 0 || len(args)/arity > 32 {
		return ""
	}
	var filters []string
	for len(args) > 0 {
		path := strings.TrimPrefix(unquoteModule(args[0]), "$")
		path = strings.TrimPrefix(path, ".")
		if path == "" || strings.HasPrefix(path, ".") || len(path) > 1024 {
			return ""
		}
		var keys []string
		for path != "" {
			m := modulePathComponent.FindStringSubmatch(path)
			if m == nil || len(keys) >= 16 {
				return ""
			}
			key := m[1]
			switch {
			case key == "", key[0] == '"', key[0] == '\'':
				if key == "" {
					key = m[2]
				} else {
					key = unquoteModule(key)
				}
				data, _ := json.Marshal(key)
				key = string(data)
			case key != "*":
				index, err := strconv.Atoi(key)
				if err != nil || index >= 2048 {
					return ""
				}
				key = strconv.Itoa(index)
			}
			keys = append(keys, key)
			path = path[len(m[0]):]
			if path != "" && path[0] != '.' && path[0] != '[' {
				return ""
			}
		}
		action := "del(@)"
		if arity == 2 {
			value := args[1]
			if len(value) > 8<<10 {
				return ""
			}
			if !json.Valid([]byte(value)) {
				data, _ := json.Marshal(unquoteModule(value))
				value = string(data)
			}
			action = "@ = " + value
		}
		var filter string
		for i := len(keys) - 1; i >= 0; i-- {
			key := keys[i]
			if key == "*" {
				if filter == "" {
					return ""
				}
				filter = `if type == "array" then map(` + filter + `) else . end`
				continue
			}
			ref := ".[" + key + "]"
			guard := `type == "object"`
			if key[0] != '"' {
				guard = `type == "array"`
			}
			op := ref + " |= (" + filter + ")"
			if filter == "" && verb == "json-add" {
				if !strict {
					guard += " and " + ref + " == null"
				}
				if key[0] != '"' {
					guard += " and length >= " + key
				}
			} else {
				guard += " and has(" + key + ")"
				if !strict && filter == "" {
					for _, empty := range []string{"null", "false", `""`, "0"} {
						guard += " and " + ref + " != " + empty
					}
				}
			}
			if filter == "" {
				op = strings.Replace(action, "@", ref, 1)
			}
			filter = "if " + guard + " then " + op + " else . end"
		}
		filters = append(filters, filter)
		args = args[arity:]
	}
	result := strings.Join(filters, " | ")
	if len(result) > 8<<10 {
		return ""
	}
	return result
}
