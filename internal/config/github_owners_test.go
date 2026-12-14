package config

import (
	"reflect"
	"testing"
)

func TestGitHubOwners(t *testing.T) {
	cases := map[string][]string{
		"triageagent-dev":                   {"triageagent-dev"},
		"triageagent-dev, agent-substrate ": {"triageagent-dev", "agent-substrate"},
		"*":                                 nil,
		"":                                  nil,
	}
	for in, want := range cases {
		c := &Config{GitHubAllowOwners: in}
		if got := c.GitHubOwners(); !reflect.DeepEqual(got, want) {
			t.Errorf("%q: got %v want %v", in, got, want)
		}
	}
	if got := func() []string { c := Default(); return c.GitHubOwners() }(); !reflect.DeepEqual(got, []string{"triageagent-dev"}) {
		t.Errorf("default: got %v", got)
	}
}
