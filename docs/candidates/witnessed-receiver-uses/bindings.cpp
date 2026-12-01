struct Unit { void dispatch(); };
struct Reader { Unit* select(); };
void consume(Unit**);
void first(Reader& reader) {
  Unit* value = reader.select();
  if (!value) return;
  value->dispatch();
  {
    Unit* value = reader.select();
    value->dispatch();
  }
  value->dispatch();
}
void second(Reader& reader) {
  Unit* value = reader.select();
  value->dispatch();
}
void changed(Reader& reader, Unit* other) {
  Unit* value = reader.select();
  value = other;
  value->dispatch();
}
void escaped(Reader& reader) {
  Unit* value = reader.select();
  consume(&value);
  value->dispatch();
}
void text(Reader& reader) {
  Unit* value = reader.select();
  // value->dispatch();
  static_cast<void>("value->dispatch()");
  value->dispatch();
}
