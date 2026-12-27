package XML::Simple;
# Test fixture (98-02): simulates a CI runner without XML::Simple.
# Only ever put on @INC by the SPOTON_REQUIRE_PARSERS gates of t/core/83_help_links.t.
die "t/fixtures/no-parsers: XML::Simple deliberately absent\n";
1;
