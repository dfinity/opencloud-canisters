/// Per-engine metadata store. Kept separate from `Engine` so
/// list/get calls that don't need it don't pay for it, and so
/// metadata shape can evolve independently.
///
/// `mo:core/Map` is mutable: `put`/`delete` mutate the captured map in
/// place. The stable var lives in `main.mo`; the service never
/// reassigns it.

import Map "mo:core/Map";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Store = Map.Map<Types.EngineId, Types.Metadata>;

	public class Service(store : Store) {

		public func get(id : Types.EngineId) : ?Types.Metadata = Map.get(store, Text.compare, id);

		public func put(id : Types.EngineId, m : Types.Metadata) = Map.add(store, Text.compare, id, m);

		public func delete(id : Types.EngineId) = Map.remove(store, Text.compare, id);
	};
};
