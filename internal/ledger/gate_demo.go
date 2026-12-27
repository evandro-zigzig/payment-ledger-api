package ledger

// GateDemo exists only to test the SonarCloud quality gate. Do not merge.
func GateDemo(value int) string {
	switch {
	case value < 1:
		return "a"
	case value < 2:
		return "b"
	case value < 3:
		return "c"
	case value < 4:
		return "d"
	case value < 5:
		return "e"
	case value < 6:
		return "f"
	case value < 7:
		return "g"
	case value < 8:
		return "h"
	case value < 9:
		return "i"
	case value < 10:
		return "j"
	case value < 11:
		return "k"
	default:
		return "z"
	}
}
