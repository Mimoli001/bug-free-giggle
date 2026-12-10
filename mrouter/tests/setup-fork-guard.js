// The Mrouter fork restricts live routing to opencode + qoder. Upstream tests
// exercise the full provider registry, so disable the guard by default here;
// fork-specific tests can set MROUTER_ONLY_PROVIDERS themselves.
process.env.MROUTER_ONLY_PROVIDERS ??= "";
