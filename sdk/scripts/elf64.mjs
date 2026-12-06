
const ELF_MAGIC = [0x7f, 0x45, 0x4c, 0x46];
const ELF64_HEADER_BYTES = 64;
const ELF64_SECTION_HEADER_BYTES = 64;
const ELF_CLASS_OFFSET = 4;
const ELF_CLASS_64 = 2;
const ELF_DATA_OFFSET = 5;
const ELF_DATA_LITTLE_ENDIAN = 1;
const ELF_SECTION_TABLE_OFFSET_AT = 0x28;
const ELF_SECTION_ENTRY_BYTES_AT = 0x3a;
const ELF_SECTION_COUNT_AT = 0x3c;
const ELF_SECTION_NAMES_INDEX_AT = 0x3e;
const ELF64_SYMBOL_BYTES = 24;
const ELF_SYMBOL_TYPE_MASK = 0x0f;

export const ELF_SECTION_TYPE_SYMTAB = 2;
export const ELF_SYMBOL_TYPE_FUNC = 2;

export function isElf(bytes) {
  return ELF_MAGIC.every((byte, index) => bytes[index] === byte);
}

export function requireElf64(bytes) {
  if (!isElf(bytes)) throw new Error("is not an ELF file");
  if (bytes.length < ELF64_HEADER_BYTES) throw new Error("is too short for an ELF64 header");
  if (bytes[ELF_CLASS_OFFSET] !== ELF_CLASS_64 || bytes[ELF_DATA_OFFSET] !== ELF_DATA_LITTLE_ENDIAN) {
    throw new Error("is not an ELF64 little-endian file");
  }
}

function readSection(bytes, at) {
  return {
    nameOffset: bytes.readUInt32LE(at),
    type: bytes.readUInt32LE(at + 4),
    offset: Number(bytes.readBigUInt64LE(at + 24)),
    size: Number(bytes.readBigUInt64LE(at + 32)),
    link: bytes.readUInt32LE(at + 40),
  };
}

export function readSections(bytes) {
  const tableOffset = Number(bytes.readBigUInt64LE(ELF_SECTION_TABLE_OFFSET_AT));
  const entryBytes = bytes.readUInt16LE(ELF_SECTION_ENTRY_BYTES_AT);
  const count = bytes.readUInt16LE(ELF_SECTION_COUNT_AT);
  if (count > 0 && entryBytes < ELF64_SECTION_HEADER_BYTES) {
    throw new Error("an ELF section header is smaller than 64 bytes");
  }
  if (tableOffset + count * entryBytes > bytes.length) {
    throw new Error("the section header table runs past the end of the file");
  }
  const sections = [];
  for (let index = 0; index < count; index++) {
    sections.push(readSection(bytes, tableOffset + index * entryBytes));
  }
  return sections;
}

export function requireSectionInFile(bytes, section, label) {
  if (section.offset + section.size > bytes.length) {
    throw new Error(`${label} runs past the end of the file`);
  }
}

export function readString(bytes, table, nameOffset, what) {
  const start = table.offset + nameOffset;
  const end = bytes.indexOf(0, start);
  if (nameOffset >= table.size || end === -1 || end >= table.offset + table.size) {
    throw new Error(`${what} runs past its string table`);
  }
  return bytes.toString("utf8", start, end);
}

export function readNamedSections(bytes) {
  const sections = readSections(bytes);
  if (sections.length === 0) return [];
  const namesIndex = bytes.readUInt16LE(ELF_SECTION_NAMES_INDEX_AT);
  const names = sections[namesIndex];
  if (namesIndex === 0 || !names) throw new Error("has no section name table");
  requireSectionInFile(bytes, names, "the section name table");
  return sections.map((section) => ({ ...section, name: readString(bytes, names, section.nameOffset, "a section name") }));
}

export function* symbols(bytes, symtab) {
  const count = Math.floor(symtab.size / ELF64_SYMBOL_BYTES);
  for (let index = 0; index < count; index++) {
    const at = symtab.offset + index * ELF64_SYMBOL_BYTES;
    yield {
      nameOffset: bytes.readUInt32LE(at),
      type: bytes[at + 4] & ELF_SYMBOL_TYPE_MASK,
      address: bytes.readBigUInt64LE(at + 8),
      size: Number(bytes.readBigUInt64LE(at + 16)),
    };
  }
}
