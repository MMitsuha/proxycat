package libmihomo

import "testing"

func TestValidateMitmRulePattern(t *testing.T) {
	for _, pattern := range []string{"", "(?<=prefix)suffix", "(a)\\1"} {
		if err := ValidateMitmRulePattern(pattern); err != nil {
			t.Errorf("rejected valid pattern %q: %v", pattern, err)
		}
	}
	if err := ValidateMitmRulePattern("["); err == nil {
		t.Error("accepted an unclosed character class")
	}
}
