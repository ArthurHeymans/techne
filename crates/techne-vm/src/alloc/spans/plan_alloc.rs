{
    match fit {
        Some((o, l)) => {
            let insert = if l > len { Some((o + len, l - len)) } else { None };
            Some(AllocPlan { off: o, top, free_bytes: free_bytes - len, remove: Some(o), insert })
        }
        None => {
            if cap - top < len {
                None
            } else {
                Some(AllocPlan { off: top, top: top + len, free_bytes, remove: None, insert: None })
            }
        }
    }
}
