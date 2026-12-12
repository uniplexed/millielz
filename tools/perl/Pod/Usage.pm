# SPDX-License-Identifier: MIT

# Stub for the Pod::Usage module that Git for Windows' perl does not ship.
# Verilator only uses it to print --help text.
package Pod::Usage;
use Exporter 'import';
our @EXPORT = ('pod2usage');
sub pod2usage { print STDERR "verilator: invalid usage, see the Verilator manual\n"; exit 1; }
1;
