package libmihomo

import "github.com/metacubex/mihomo/rewrite"

// ValidateMitmRulePattern checks an explicit rule pattern using the profile compiler.
func ValidateMitmRulePattern(pattern string) error {
	_, err := rewrite.CompileRulePattern(pattern)
	return err
}

// ValidateMitmRuleScript checks inline rewrite source with the profile compiler.
func ValidateMitmRuleScript(source string) error {
	return rewrite.ValidateScript(source)
}
