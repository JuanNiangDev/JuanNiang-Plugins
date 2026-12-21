package main

import "testing"

func TestValidateManifestMemory(t *testing.T) {
	tests := []struct {
		name   string
		config PluginMemoryConfig
		want   int
	}{
		{name: "legacy empty config", config: PluginMemoryConfig{}, want: 0},
		{name: "working explicit", config: PluginMemoryConfig{Output: "working", LongTerm: "explicit"}, want: 0},
		{name: "none extract", config: PluginMemoryConfig{Output: "none", LongTerm: "extract"}, want: 0},
		{name: "invalid output", config: PluginMemoryConfig{Output: "forever", LongTerm: "explicit"}, want: 1},
		{name: "invalid long term", config: PluginMemoryConfig{Output: "working", LongTerm: "automatic"}, want: 1},
		{name: "both invalid", config: PluginMemoryConfig{Output: "bad", LongTerm: "bad"}, want: 2},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := len(validateManifestMemory(tt.config)); got != tt.want {
				t.Fatalf("错误数=%d，期望 %d", got, tt.want)
			}
		})
	}
}
