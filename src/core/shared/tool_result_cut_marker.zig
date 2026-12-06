pub const cut_marker_start = "\n... [tool result truncated for ";

pub const cut_marker_end = " bytes]\n";

pub const cut_marker_format = cut_marker_start ++ "{s}: original {d} bytes; cap is {d}" ++ cut_marker_end;
