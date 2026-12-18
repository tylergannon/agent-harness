package modelcatalog

// Neon was present in the native Antigravity CLI inventory on December 9.
// Flash and Pro remain addressable for Gimbal compatibility, but their
// historical targets were absent from that inventory.
var antigravityFamilies = []familyVersion{
	{family: "neon", provider: "agy", version: "4", native: "gemini-4-neon-low"},
	{family: "flash", provider: "agy", version: "3.8", native: "gemini-3.8-flash-medium", historical: true},
	{family: "flash", provider: "agy", version: "3.7", native: "gemini-3.7-flash-medium", historical: true},
	{family: "flash", provider: "agy", version: "3.6", native: "gemini-3.6-flash-medium", historical: true},
	{family: "pro", provider: "agy", version: "3.1", native: "gemini-3.1-pro-high", historical: true},
}
