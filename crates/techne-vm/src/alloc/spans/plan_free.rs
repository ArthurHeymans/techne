{
    // Counted free again as it merges; what reaches `top` is not.
    let free_bytes = free_bytes + len;
    if let Some(l) = right {
        len += l;
    }
    let mut remove_left = None;
    if let Some((o, l)) = prev {
        if o + l == off {
            remove_left = Some(o);
            off = o;
            len += l;
        }
    }
    if off + len == top {
        FreePlan { top: off, free_bytes: free_bytes - len, remove_left, insert: None }
    } else {
        FreePlan { top, free_bytes, remove_left, insert: Some((off, len)) }
    }
}
