// The signed build substitutes a unique generation in the staged sources.
// Never read the executable's identity from a bundle that may have been replaced.
public enum PowerServiceBuild {
    public static let current = "nightr-v2-development"
}
