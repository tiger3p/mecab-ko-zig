// SPDX-License-Identifier: BSD-3-Clause
//! UTF-8 Korean morphological analysis using immutable MeCab-ko dictionaries.
//!
//! Load Dictionary, Characters and Costs once, then borrow them through
//! CandidateModel.initWithAssets. Keep their addresses stable until the model
//! and its workers are released and all borrowed views are no longer used.
//! Use one Analyzer per concurrent request.
//!
//! Analysis results borrow the request input, dictionaries and worker storage.
//! The next mutating worker operation invalidates its previous result, even on
//! failure. Reading result() or making a snapshot preserves the borrowed view.
//! Use snapshot for an owning result that outlives those resources; deinit it
//! exactly once. StructuredWorker and FilterWorker add separate search policies.

pub const Dictionary = @import("lexicon/dictionary.zig").Dictionary;
pub const PreparedDictionary = @import("lexicon/prepared_dictionary.zig");
pub const source_compiler = @import("lexicon/source_compiler.zig");
pub const user_dictionary = @import("lexicon/user_dictionary.zig");
pub const UserDictionaryBuilder = user_dictionary.UserDictionaryBuilder;
pub const PreparedUserDictionary = user_dictionary.PreparedUserDictionary;
pub const SystemProfile = user_dictionary.SystemProfile;
pub const Worker = @import("lexicon/dictionary.zig").Worker;
pub const OwnedResult = @import("lexicon/dictionary.zig").OwnedResult;
pub const Candidate = @import("lexicon/dictionary.zig").Candidate;
pub const Span = @import("lexicon/dictionary.zig").Span;
pub const Costs = @import("lexicon/costs.zig").Costs;
pub const Characters = @import("lexicon/characters.zig").Characters;
pub const CandidateModel = @import("analysis/candidates.zig").Model;
pub const CandidateWorker = @import("analysis/candidates.zig").Worker;
pub const runtime_model = @import("analysis/runtime_model.zig");
pub const RuntimeModel = runtime_model.RuntimeModel;
pub const ModelLease = runtime_model.Lease;
pub const Analyzer = @import("analysis/one_best.zig").Worker;
pub const Analysis = @import("analysis/one_best.zig").Result;
pub const OwnedAnalysis = @import("analysis/one_best.zig").OwnedResult;
pub const structured = @import("search/structured.zig");
pub const StructuredWorker = structured.Worker;
pub const StructuredResult = structured.Result;
pub const OwnedStructuredResult = structured.OwnedResult;
pub const DecompoundMode = structured.Mode;
pub const filters = @import("search/filters.zig");
pub const FilterWorker = filters.Worker;
pub const FilterOptions = filters.Options;
pub const FilterResult = filters.Result;
pub const OwnedFilterResult = filters.OwnedResult;

test {
    _ = @import("tests/dictionary_test.zig");
    _ = @import("tests/candidates_test.zig");
    _ = @import("tests/costs_owned_test.zig");
    _ = @import("tests/one_best_test.zig");
    _ = @import("tests/structured_test.zig");
    _ = @import("tests/filters_test.zig");
    _ = @import("tests/two_user_test.zig");
    _ = @import("tests/user_csv_test.zig");
    _ = @import("tests/user_dictionary_test.zig");
    _ = @import("tests/user_integration_test.zig");
    _ = @import("tests/runtime_model_test.zig");
    _ = @import("tests/source_compiler_test.zig");
}
