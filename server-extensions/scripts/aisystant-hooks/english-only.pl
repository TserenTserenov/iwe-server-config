#!/usr/bin/env perl
# English-only check: `files` reads a staged diff, `message` reads a commit message,
# `text` reads what gh is about to send: a title, a description, a comment.
# Works on bytes, so text in another encoding neither fails nor matches by accident.
use strict;
use warnings;

my ($what, $repo, $exceptions) = @ARGV;
my $cyrillic = qr/[\xD0-\xD3][\x80-\xBF]|\xD4[\x80-\xAF]/;    # U+0400..U+052F in UTF-8
# A repository must not state the language rule: the rule lives only on this computer.
my $rule_in_files = qr/\bno[- ]cyrillic|cyrillic (?:check|gate|is not)|english[- ]only|only english|\bwritten in english\b(?! and)|(?:must|should) be in english/i;
my $rule_in_texts = qr/$rule_in_files|cyrillic|no russian|without russian/i;
my $escaped = qr/\\u0(?:4[0-9a-f]|5[0-2])[0-9a-f]/i;    # the same letters in JSON
my ($strings_allowed, @paths, @found) = (0);

open my $list, '<', $exceptions or die "english-only: cannot read $exceptions: $!\n";
while (<$list>) {
    next if /^\s*(#|$)/;
    my ($name, $rule) = split;
    next unless lc $name eq lc $repo;
    if ($rule eq 'strings') { $strings_allowed = 1 } else { push @paths, $rule }
}
close $list;

sub excepted { my $file = shift; return grep { $_ eq '*' || index($file, $_) == 0 } @paths }

# In repositories that talk to Russian-speaking users the code may hold Russian text,
# but comments and documentation are in English.
sub is_user_text {
    my ($file, $line) = @_;
    return 1 if $file =~ m{(^|/)(tests?|__tests__|fixtures|locales|i18n|prompts)/|[._]test\.\w+$|(^|/)test_[^/]*$};
    return 0 if $file =~ /\.(md|rst)$/;
    # A comment may quote a Russian text of the interface.
    (my $unquoted = $line) =~ s/«.*?»|"[^"]*"|`[^`]*`//g;
    return 1 if $unquoted !~ /$cyrillic/;
    return 0 if $file =~ /\.(ts|tsx|js|mjs|jsx|go)$/ && $line =~ m{^\s*(//|/\*|\*\s)};
    # '## ' is a heading inside a multi-line prompt, not a comment.
    return 0 if $file =~ /\.(py|sh|ya?ml|toml)$/ && $line =~ /^\s*#(?!#+\s)/;
    return 0 if $file =~ /\.sql$/ && $line =~ /^\s*--/;
    return 1;
}

if ($what ne 'files') {
    while (<STDIN>) {
        if ($what eq 'message') {
            last if /^# -+ >8 -+/;
            next if /^#\s/;    # git's own comments; '#text' given with -m is a part of the message
        }
        push @found, "$what: $_" if /$cyrillic/ || ($what eq 'text' && /$escaped/);
        push @found, "$what: states the language rule, describe the change itself: $_" if /$rule_in_texts/;
        push @found, "$what: work item number, readers cannot open it: $_"
          if $repo =~ /^method-library/i && m{(?<![\w/])WP[- ]?\d+}i;
    }
} else {
    my ($file, $header, $added) = ('', 0, 0);
    while (<STDIN>) {
        if (/^diff --git /) { ($file, $header, $added) = ('', 1, 0); next }
        if (/^@@ /) { $header = 0; next }
        if ($header) {
            $added = 1 if /^new file mode/;
            $file = $1 if m{^\+\+\+ "?b/(.*?)"?\t?$} || /^rename to "?(.*?)"?$/;
            push @found, "file name: $file\n"
              if $file && ($added || /^rename to/) && /^(\+\+\+|rename to)/ && $file =~ /$cyrillic/ && !excepted($file);
            next;
        }
        next unless s/^\+//;
        push @found, "$file: states the language rule: $_"
          if /$rule_in_files/ && !excepted($file);
        next unless /$cyrillic/;
        next if excepted($file) || ($strings_allowed && is_user_text($file, $_));
        push @found, "$file: $_";
    }
}
exit 0 unless @found;

print STDERR $what eq 'text' ? "Not sent" : "Commit stopped", ": aisystant/$repo is kept in English.\n";
print STDERR "  $_" for @found > 20 ? @found[0 .. 19] : @found;
print STDERR "  ... and ", @found - 20, " more\n" if @found > 20;
print STDERR "The rule lives only on this computer: say what changes, not why the language matters.\n" if grep { /states the language rule/ } @found;
print STDERR "Rewrite in English. Text for Russian-speaking users: list its folder in $exceptions.\n";
exit 1;
