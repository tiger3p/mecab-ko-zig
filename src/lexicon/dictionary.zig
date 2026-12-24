// SPDX-License-Identifier: BSD-3-Clause
// Public dictionary facade: immutable images and request-local lookup owners.
const image = @import("dictionary_image.zig");
const lookup = @import("dictionary_lookup.zig");
const entry = @import("entry.zig");
pub const Dictionary = image.Dictionary;
pub const Span = entry.Span;
pub const Entry = entry.Entry;
pub const EntryRef = entry.Ref;
pub const EntryRange = entry.Range;
pub const Candidate = lookup.Candidate;
pub const Prefix = lookup.Prefix;
pub const RangePrefix = lookup.RangePrefix;
pub const PrefixIterator = lookup.PrefixIterator;
pub const Worker = lookup.Worker;
pub const OwnedResult = lookup.OwnedResult;
